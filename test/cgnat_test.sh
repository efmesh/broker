#!/bin/sh
# CGNAT case (efmesh-sim REPORT.md section 5): many honest camp gateways behind ONE public IPv4, on the trusted
# camp port 8884, while someone else behind the same address floods the public port 8883.
# Runs on the Docker host (macOS + Colima). Same shape as test/nft_test.sh: ruleset loaded in the broker's own
# netns; private network efmcg-net; everything removed on exit.
#
#   efmcg-broker  eclipse-mosquitto:2 with config/ (+ test-only observer reading msh/#)
#   efmcg-fw      alpine + nftables in the broker's netns
#   efmcg-obs     observer subscriber (on 8883: topics are shared across listeners)
#   efmcg-nat     THE shared public address: 30 camp gateways on 8884 AND a public flooder on 8883
#   efmcg-other   a different address (control)
#   efmcg-rev     an address that earns an 8884 ban (reverse direction: must not ban it on 8883)
#
# The 30 gateways all log in as the one test camp login (camp-sherwood) with 30 different client ids; the
# firewall keys on source address only, so the login does not change what is measured here.
# Usage: sh test/cgnat_test.sh        (exit 0 = all checks passed)
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT=$(pwd)
P=efmcg; NET=$P-net; IMG=efm-nft-tools:1; MOSQ=eclipse-mosquitto:2; B=$P-broker
CA="--cafile /certs/server.crt --insecure"
NGW=30
pass=0; fail=0
ok(){ echo "PASS $1"; pass=$((pass+1)); }; bad(){ echo "FAIL $1"; fail=$((fail+1)); }; info(){ echo "INFO $1"; }
waitload(){ i=0; while :; do l=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print int($2)}'); [ -z "$l" ] && return 0
  [ "$l" -lt 12 ] && return 0; i=$((i+1)); [ $i -gt 40 ] && { echo "ABORT: load $l >= 12 for 20 min"; exit 3; }
  echo "load $l >= 12, waiting 30 s"; sleep 30; done; }
drun(){ waitload; docker run "$@"; }
# Shared Mac (Colima VM 1 GiB): every container has an explicit --memory; this suite's total stays under 450 MB.
mem(){ case $1 in nat) echo 128m;; other) echo 64m;; rev) echo 32m;; *) echo 24m;; esac; }   # broker 64 + fw 24 + 24 + 128 + 64 + 32 = 336 MB   # wait for 1-min load < 12 before EVERY container start
CS="$B $P-fw $P-obs $P-nat $P-other $P-rev"
cleanup(){ docker rm -f $CS >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; [ -n "$RUN" ] && rm -rf "$RUN"; }
RUN=; cleanup; RUN=$(mktemp -d "$ROOT/.run-nft.XXXXXX") && chmod 755 "$RUN" || exit 2; trap cleanup EXIT INT TERM

waitload
sed -e 's#^acl_file .*#acl_file /x/acl#' -e 's#^password_file /mosquitto/config/passwd$#password_file /x/passwd#' config/mosquitto.conf > "$RUN/mosquitto.conf"
. test/testacl.sh; mk_test_acl "$RUN/acl"; mk_test_passwd "$RUN/passwd"   # + test-only observer and fake camp ids
docker image inspect $IMG >/dev/null 2>&1 || printf 'FROM alpine:3.22\nRUN apk add --no-cache nftables\n' | docker build -q -t $IMG - >/dev/null || exit 2
docker network create $NET >/dev/null || exit 2
drun -d --name $B --memory 64m --network $NET -v "$ROOT/config:/mosquitto/config:ro" -v "$ROOT/certs:/mosquitto/certs:ro" \
  -v "$RUN:/x:ro" $MOSQ mosquitto -c /x/mosquitto.conf >/dev/null || exit 2
drun -d --name $P-fw --memory 24m --network container:$B --cap-add NET_ADMIN -v "$ROOT/deploy:/deploy:ro" $IMG sleep 1200 >/dev/null || exit 2
for c in obs nat other rev; do
  drun -d --name $P-$c --memory $(mem $c) --network $NET -v "$ROOT/test:/t:ro" -v "$ROOT/certs:/certs:ro" $MOSQ sleep 1200 >/dev/null || exit 2
done
ip(){ docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $P-$1; }
NATIP=$(ip nat); OTHERIP=$(ip other); REVIP=$(ip rev)
echo "broker $(ip broker)  shared CGNAT address $NATIP  other $OTHERIP  rev $REVIP"
sleep 1
X(){ c=$1; shift; docker exec $P-$c sh -c "$*"; }
GW='-u efgw -P $(cat /t/.efgw.pw)'; CAMP='-u camp-sherwood -P $(cat /t/.camp.pw)'
# pub <container> <id> <payload>: public login on 8883;  cpub: camp login on 8884
pub(){ X "$1" "timeout ${4:-8} mosquitto_pub -h $B -p 8883 $CA $GW -i '$2' -t 'msh/EF/2/e/Weather/$2' -m '$3' -q 1" >/dev/null 2>&1; }
cpub(){ X "$1" "timeout ${4:-8} mosquitto_pub -h $B -p 8884 $CA $CAMP -i '$2' -t 'msh/EFT/2/e/Weather/$2' -m '$3' -q 1" >/dev/null 2>&1; }
X obs "nohup mosquitto_sub -h $B -p 8883 $CA -u observer -P \$(cat /t/.observer.pw) -t 'msh/#' -v > /tmp/obs.log 2>&1 &"
sleep 2
got(){ X obs "grep -c -- '$1' /tmp/obs.log || true" 2>/dev/null; }
inset(){ docker exec $P-fw nft get element inet efmesh $1 "{ $2 }" >/dev/null 2>&1; }
named(){ docker exec $P-fw nft list counter inet efmesh $1 | awk '/packets/{print $2}'; }
# established connections from the shared address to a port (hex 22B3 = 8883, 22B4 = 8884), from its socket table
estab(){ X nat "awk '\$3 ~ /:$1\$/ && \$4==\"01\"' /proc/net/tcp | wc -l" 2>/dev/null | tr -d ' '; }
# gateways (distinct client topics) that delivered at least one cg- message since the observer log was cleared
gws(){ X obs "grep -o 'msh/EFT/2/e/MediumFast/!cg[0-9]* cg-' /tmp/obs.log | sort -u | wc -l" 2>/dev/null | tr -d ' '; }

echo "== 0. controls, no firewall"
cpub nat '!ca000001' ctl-camp-pre; pub nat '!gw000001' ctl-pub-pre; sleep 1
[ "$(got ctl-camp-pre)" -ge 1 ] && ok "positive control: camp login on 8884 -> observer" || { bad "camp pipeline broken; nothing below is meaningful"; exit 1; }
[ "$(got ctl-pub-pre)" -ge 1 ] && ok "positive control: public login on 8883 -> observer" || { bad "public pipeline broken"; exit 1; }

echo "== 1. load ruleset"
waitload
docker exec $P-fw nft -f /deploy/nftables-efmesh.nft || { bad "ruleset failed to load"; exit 1; }
cpub nat '!ca000001' ctl-camp-post; pub nat '!gw000001' ctl-pub-post; sleep 1
[ "$(got ctl-camp-post)" -ge 1 ] && ok "positive control: camp on 8884 publishes through the firewall" || bad "camp on 8884 blocked by the firewall"
[ "$(got ctl-pub-post)" -ge 1 ] && ok "positive control: public on 8883 publishes through the firewall" || bad "public on 8883 blocked by the firewall"

echo "== 2. $NGW camp gateways behind ONE address ($NATIP) on 8884: each holds a connection, publishes every 2 s for 90 s"
X obs ': > /tmp/obs.log'
docker exec -d -e B=$B -e N=$NGW $P-nat sh -c '
for k in $(seq 1 $N); do id=$(printf "!cg%06d" $k)
  ( i=0; while [ $i -lt 45 ]; do echo "cg-$k-$i"; i=$((i+1)); sleep 2; done ) | timeout 100 mosquitto_pub -h $B -p 8884 \
    --cafile /certs/server.crt --insecure -u camp-sherwood -P "$(cat /t/.camp.pw)" -i "$id" -t "msh/EFT/2/e/MediumFast/$id" -l -q 1 >/dev/null 2>&1 &
done'
sleep 12
e=$(estab 22B4); g=$(gws)
info "t=12 s: $e established to 8884 from $NATIP; $g/$NGW gateways delivered"
[ "$e" = "$NGW" ] && ok "all $NGW camp gateways connected from one address (cap 64; the old 8883 cap of 20 kept 10 out)" || bad "only $e/$NGW camp connections established"
[ "$g" = "$NGW" ] && ok "all $NGW camp gateways publish (observer saw every one)" || bad "only $g/$NGW camp gateways delivered"
inset camp_ban4 $NATIP && bad "shared address banned on 8884 by honest camps" || ok "shared address not banned on 8884 by $NGW honest camps"
info "8884 counters: conncap $(named camp_conncap_drop) throttle $(named camp_throttle_drop) bans $(named camp_ban_connrate)/$(named camp_ban_flood)"

echo "== 3. public flood on 8883 from the SAME address (10 connections) while the camps keep publishing"
waitload
X nat "head -c 300 /dev/urandom | tr -dc A-Za-z0-9 | head -c 200 > /tmp/p; awk -v p=\"fl-\$(cat /tmp/p)\" 'BEGIN{while(i++<20000)print p}' > /tmp/lines"
docker exec -d -e B=$B $P-nat sh -c 'for k in $(seq 1 10); do ( (while cat /tmp/lines; do :; done) | timeout 30 mosquitto_pub -h $B -p 8883 --cafile /certs/server.crt --insecure -u efgw -P "$(cat /t/.efgw.pw)" -i flood-$k -t "msh/EF/2/e/MediumFast/!f100d000" -l >/dev/null 2>&1 ) & done'
tb=; for t in $(seq 1 30); do sleep 1; inset ban4 $NATIP && { tb=$t; break; }; done
[ -n "$tb" ] && ok "public flood from $NATIP banned on 8883 (ban4) after ~$tb s" || bad "public flood from $NATIP never banned on 8883"
inset camp_ban4 $NATIP && bad "the 8883 ban also put $NATIP in camp_ban4" || ok "$NATIP NOT in camp_ban4: the 8883 ban did not reach 8884"
X obs ': > /tmp/obs.log'
sleep 12
e=$(estab 22B4); g=$(gws)
info "12 s into the 8883 ban: $e camp connections established, $g/$NGW gateways delivered since the ban"
[ "$e" = "$NGW" ] && ok "all $NGW camp connections from the banned address still up on 8884" || bad "camp connections dropped to $e/$NGW"
[ "$g" = "$NGW" ] && ok "all $NGW camp gateways kept publishing on 8884 during the 8883 ban" || bad "only $g/$NGW camp gateways delivered during the 8883 ban"
cpub nat '!ca000002' new-camp-during-ban; sleep 1
[ "$(got new-camp-during-ban)" -ge 1 ] && ok "a NEW camp connection from the banned address is accepted on 8884" || bad "new camp connection from the banned address refused on 8884"
pub nat '!gw000001' pub-during-ban 5; sleep 1
[ "$(got pub-during-ban)" = 0 ] && ok "the banned address is refused on 8883 (the ban is real)" || bad "banned address still publishes on 8883"
pub other '!gw000002' other-during-ban; sleep 1
[ "$(got other-during-ban)" -ge 1 ] && ok "a different address still publishes on 8883" || bad "different address blocked on 8883"
info "counters: banned_drop $(named banned_drop) ban_flood $(named ban_flood) throttle_drop $(named throttle_drop) | camp_banned_drop $(named camp_banned_drop) camp_throttle_drop $(named camp_throttle_drop)"

echo "== 4. reverse: an 8884 ban (connect loop) must not ban the same address on 8883"
waitload
cpub rev '!ca000003' rev-ctl; sleep 1
[ "$(got rev-ctl)" -ge 1 ] && ok "positive control: $REVIP publishes on 8884 before the loop" || bad "$REVIP cannot publish on 8884 before the loop"
docker exec -d -e B=$B $P-rev sh -c 'end=$(($(date +%s)+25)); for j in $(seq 1 40); do (while [ $(date +%s) -lt $end ]; do nc -w 1 $B 8884 </dev/null >/dev/null 2>&1; done &); done'
tb=; for t in $(seq 1 25); do sleep 1; inset camp_ban4 $REVIP && { tb=$t; break; }; done
[ -n "$tb" ] && ok "8884 connect loop from $REVIP banned (camp_ban4) after ~$tb s" || bad "8884 connect loop never banned"
inset ban4 $REVIP && bad "the 8884 ban also put $REVIP in ban4" || ok "$REVIP NOT in ban4: the 8884 ban did not reach 8883"
pub rev '!gw000003' rev-on-8883; sleep 1
[ "$(got rev-on-8883)" -ge 1 ] && ok "$REVIP still publishes on 8883 while banned on 8884" || bad "$REVIP blocked on 8883"
cpub rev '!ca000003' rev-on-8884 5; sleep 1
[ "$(got rev-on-8884)" = 0 ] && ok "$REVIP refused on 8884 (the ban is real)" || bad "$REVIP still publishes on 8884"

echo "== counters"
docker exec $P-fw nft list counters table inet efmesh | awk '/counter /{n=$2} /packets/{print "   " n ": " $0}'
echo "summary: $pass pass, $fail fail"; [ $fail -eq 0 ]
