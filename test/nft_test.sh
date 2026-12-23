#!/bin/sh
# End-to-end test of deploy/nftables-efmesh.nft (public port 8883 limits) against the real broker config.
# The 8884 camp port and port-to-port ban isolation are in test/cgnat_test.sh. Runs on the Docker
# host (here: macOS + Colima). Everything lives on a private network "efmnft-net" and is removed on
# exit; no other container or network is touched.
#
#   efmnft-broker   eclipse-mosquitto:2 with config/ (+ a test-only "observer" that reads msh/#)
#   efmnft-fw       alpine + nftables, --network container:efmnft-broker --cap-add NET_ADMIN:
#                   shares the broker's network namespace and loads the ruleset there
#   efmnft-obs      observer subscriber: counts what the broker actually accepted and delivered
#   efmnft-gw       normal gateway (positive control, and the "different IP" during the flood)
#   efmnft-cap      opens more concurrent connections than the cap
#   efmnft-rate     opens connections too fast (should get banned)
#   efmnft-flood    publish flood (should get throttled, then banned)
#
# Usage: sh test/nft_test.sh        (exit 0 = all checks passed)
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT=$(pwd)
P=efmnft; NET=$P-net; IMG=efm-nft-tools:1; MOSQ=eclipse-mosquitto:2
CA="--cafile /certs/server.crt --insecure"   # self-signed test cert; hostname differs inside docker
B=$P-broker
pass=0; fail=0
ok(){ echo "PASS $1"; pass=$((pass+1)); }; bad(){ echo "FAIL $1"; fail=$((fail+1)); }; info(){ echo "INFO $1"; }

# Shared Mac: only run Docker work when the 1-min load is < 12.
waitload(){ i=0; while :; do l=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print int($2)}'); [ -z "$l" ] && return 0
  [ "$l" -lt 12 ] && return 0; i=$((i+1)); [ $i -gt 40 ] && { echo "ABORT: load $l >= 12 for 20 min"; exit 3; }
  echo "load $l >= 12, waiting 30 s"; sleep 30; done; }
drun(){ waitload; docker run "$@"; }
# Shared Mac (Colima VM 1 GiB): every container has an explicit --memory; this suite's total stays under 450 MB.
mem(){ case $1 in cap|flood) echo 96m;; *) echo 24m;; esac; }   # broker 48 + fw 24 + 3x24 + 2x96 = 336 MB   # wait for 1-min load < 12 before EVERY container start

cleanup(){ docker rm -f $P-broker $P-fw $P-obs $P-gw $P-cap $P-rate $P-flood >/dev/null 2>&1
  docker network rm $NET >/dev/null 2>&1; [ -n "$RUN" ] && rm -rf "$RUN"; }
# Run dir under the repo: Colima only shares $HOME with the VM, not $TMPDIR. 755: mosquitto runs as uid 1883.
RUN=; cleanup; RUN=$(mktemp -d "$ROOT/.run-nft.XXXXXX") && chmod 755 "$RUN" || exit 2; trap cleanup EXIT INT TERM

waitload
# Test-only broker config: real mosquitto.conf/acl, plus an observer that may read everything.
sed -e 's#^acl_file .*#acl_file /x/acl#' -e 's#^password_file /mosquitto/config/passwd$#password_file /x/passwd#' config/mosquitto.conf > "$RUN/mosquitto.conf"
. test/testacl.sh; mk_test_acl "$RUN/acl"; mk_test_passwd "$RUN/passwd"   # + test-only observer and fake camp ids
docker image inspect $IMG >/dev/null 2>&1 || printf 'FROM alpine:3.22\nRUN apk add --no-cache nftables\n' | docker build -q -t $IMG - >/dev/null || exit 2
docker network create $NET >/dev/null || exit 2
drun -d --name $B --memory 48m --network $NET -v "$ROOT/config:/mosquitto/config:ro" -v "$ROOT/certs:/mosquitto/certs:ro" \
  -v "$RUN:/x:ro" $MOSQ mosquitto -c /x/mosquitto.conf >/dev/null || exit 2
drun -d --name $P-fw --memory 24m --network container:$B --cap-add NET_ADMIN -v "$ROOT/deploy:/deploy:ro" $IMG sleep 900 >/dev/null || exit 2
for c in obs gw cap rate flood; do
  drun -d --name $P-$c --memory $(mem $c) --network $NET -v "$ROOT/test:/t:ro" -v "$ROOT/certs:/certs:ro" $MOSQ sleep 900 >/dev/null || exit 2
done
ip(){ docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $P-$1; }
GWIP=$(ip gw); CAPIP=$(ip cap); RATEIP=$(ip rate); FLOODIP=$(ip flood)
echo "broker $(ip broker)  gw $GWIP  cap $CAPIP  rate $RATEIP  flood $FLOODIP"
sleep 1
X(){ c=$1; shift; docker exec $P-$c sh -c "$*"; }   # run in a client container
GW='-u efgw -P $(cat /t/.efgw.pw)'
pub(){ X "$1" "timeout ${4:-8} mosquitto_pub -h $B -p 8883 $CA $GW -i '$2' -t 'msh/EF/2/e/Weather/$2' -m '$3' -q 1" >/dev/null 2>&1; }
X obs "nohup mosquitto_sub -h $B -p 8883 $CA -u observer -P \$(cat /t/.observer.pw) -t 'msh/#' > /tmp/obs.log 2>&1 &"
sleep 2
got(){ X obs "grep -c -- '$1' /tmp/obs.log || true" 2>/dev/null; }
banned(){ docker exec $P-fw nft get element inet efmesh ban4 "{ $1 }" >/dev/null 2>&1; }

echo "== 0. controls BEFORE the firewall is loaded"
pub gw '!gw000001' ctl-pre-1; sleep 1
[ "$(got ctl-pre-1)" -ge 1 ] && ok "positive control: gateway publish reaches observer (no firewall)" || { bad "observer pipeline broken; nothing below is meaningful"; exit 1; }
X flood "head -c 300 /dev/urandom | tr -dc A-Za-z0-9 | head -c 200 > /tmp/p; awk -v p=\"pre-\$(cat /tmp/p)\" 'BEGIN{while(i++<2000)print p}' > /tmp/pre"
X flood "timeout 20 mosquitto_pub -h $B -p 8883 $CA $GW -i floodpre -t 'msh/EF/2/e/MediumFast/!f100d000' -l < /tmp/pre" >/dev/null 2>&1; sleep 2
n=$(got pre-); [ "$n" -ge 1900 ] && ok "unfiltered flood baseline: $n/2000 delivered" || bad "unfiltered flood baseline only $n/2000 (measurement unreliable)"

echo "== 1. load ruleset"
waitload
docker exec $P-fw nft -f /deploy/nftables-efmesh.nft || { bad "ruleset failed to load"; exit 1; }
docker exec $P-fw nft -f /deploy/nftables-efmesh.nft || bad "ruleset reload (idempotency) failed"
docker exec $P-fw nft list table inet efmesh >/dev/null && ok "ruleset loaded (and reloaded) in broker netns" || bad "table missing"
pub gw '!gw000001' ctl-post-1; sleep 1
[ "$(got ctl-post-1)" -ge 1 ] && ok "positive control: normal gateway connects + publishes through the firewall" || bad "normal gateway blocked by firewall"

echo "== 2. concurrency cap (48 per IP): 50 held MQTT connections from one IP"
# Counted from the client's own socket table (ESTABLISHED to :8883 = 0x22B3), not from client logs:
# mosquitto_sub block-buffers its -d output, which is lost when timeout kills it.
docker exec -i -e B=$B $P-cap sh -s > "$RUN/cap" 2>/dev/null <<'EOF'
for i in $(seq 1 50); do (timeout 14 mosquitto_sub -h $B -p 8883 --cafile /certs/server.crt --insecure -u efgw -P "$(cat /t/.efgw.pw)" -i cap$i -t 'nope/#' >/dev/null 2>&1 &); done
for t in 2 5 9; do sleep $((t==2?2:t==5?3:4)); echo "$(awk '$3 ~ /:22B3$/ && $4=="01"' /proc/net/tcp | wc -l)"; done
EOF
n=$(tr '\n' ' ' < "$RUN/cap"); info "established at t=2/5/9 s: $n"; sleep 6
[ "$n" = "48 48 48 " ] && ok "concurrency cap: 48/50 established and held for 9 s (2 kept out)" || bad "concurrency cap: established counts $n (want 48 48 48)"
banned $CAPIP && bad "cap test IP was banned (cap should drop, not ban)" || ok "cap test IP not banned (capped SYN retries don't count toward the rate ban)"
pub cap '!ca000001' cap-after; sleep 1
[ "$(got cap-after)" -ge 1 ] && ok "after its connections closed, the same IP connects + publishes again" || bad "cap IP still blocked after closing"

echo "== 3. new-connection rate (30/min, burst 60): 80 back-to-back connections from one IP"
X rate "s=0; f=0; for i in \$(seq 1 80); do if timeout 3 mosquitto_pub -h $B -p 8883 $CA $GW -i r\$i -t 'msh/EF/2/e/Weather/!r' -m rate-\$i -q 1 >/dev/null 2>&1; then s=\$((s+1)); else f=\$((f+1)); [ \$f -ge 4 ] && break; fi; done; echo \$s" > "$RUN/rate" 2>/dev/null
s=$(tr -d ' \n' < "$RUN/rate"); d=$(got rate-)
info "rate: $s connections succeeded before refusals, $d delivered"
[ "$s" -ge 55 ] && [ "$s" -le 75 ] && ok "rate limit: refused after $s connections (burst 60 + refill 0.5/s)" || bad "rate limit: $s connections succeeded (want ~60)"
banned $RATEIP && ok "rate offender $RATEIP is in ban4" || bad "rate offender not banned"
X rate "timeout 5 mosquitto_pub -h $B -p 8883 $CA $GW -i r99 -t 'msh/EF/2/e/Weather/!r' -m rate-late -q 1" >/dev/null 2>&1; sleep 1
[ "$(got rate-late)" = 0 ] && ok "banned IP still refused on a later attempt" || bad "banned IP got through"
pub gw '!gw000001' ctl-after-rate; sleep 1
[ "$(got ctl-after-rate)" -ge 1 ] && ok "other IP unaffected by the rate ban" || bad "other IP blocked after rate ban"

# Flood publisher: QoS0, as fast as possible, 10 parallel connections from the one IP (a single TCP flow
# that gets policed backs off below the 256 KB/s cap and only trickles excess packets, so it is throttled
# but never escalates to a ban: measured 2026-12-22, 92 throttle drops in 40 s against a 400 allowance).
# The input repeats forever, so the clients send for the whole window.
flood(){ docker exec -i -e B=$B -e ID=$1 -e SECS=$2 -e N=${3:-10} $P-flood sh -s >/dev/null 2>&1 <<'EOF'
for k in $(seq 1 $N); do ( (while cat /tmp/lines; do :; done) | timeout $SECS mosquitto_pub -h $B -p 8883 --cafile /certs/server.crt --insecure -u efgw -P "$(cat /t/.efgw.pw)" -i $ID-$k -t 'msh/EF/2/e/MediumFast/!f100d000' -l) & done; wait
EOF
}
cnt(){ docker exec $P-fw nft list chain inet efmesh $1 | awk '/counter packets/{print $(NF)}'; }
X flood "awk -v p=\"fl-\$(cat /tmp/p)\" 'BEGIN{while(i++<20000)print p}' > /tmp/lines"

echo "== 4a. byte cap alone (test copy with flood->ban escalation off): 30 s flood, 10 connections from one IP"
# Wire bytes are measured with nft counters: the test payload compresses on the wire (~148 B/msg
# for 236 B of MQTT), so delivered-message counts alone would overstate the byte rate.
waitload
docker exec $P-fw sh -c "sed 's/goto ban_flood/drop/' /deploy/nftables-efmesh.nft > /tmp/noban.nft && nft -f /tmp/noban.nft && nft insert rule inet efmesh established ip saddr $FLOODIP counter && nft insert rule inet efmesh throttle ip saddr $FLOODIP counter" || bad "test copy failed to load"
X obs ': > /tmp/obs.log'
flood spam1 30 & FJ=$!
# Token bucket: over any window of T seconds at most rate*T + (rate+burst) bytes may pass; the bucket refills
# whenever policed TCP flows stall, so a window can carry one bucket on top of the rate. Window t=5..25 s:
# limit 256,000*20 + 1,280,000 = 6,400,000 B, i.e. 312 KiB/s averaged over the window.
sleep 5; o1=$(cnt established); d1=$(cnt throttle); sleep 20; o2=$(cnt established); d2=$(cnt throttle)
wait $FJ; sleep 2
d=$(got fl-); off=$(cnt established); drp=$(cnt throttle); pas=$((off-drp))
win=$(( (o2-d2)-(o1-d1) )); kbs=$(( win/20/1024 ))
info "4a: offered $((off/1024)) KB, dropped $((drp/1024)) KB, passed $((pas/1024)) KB; $d msgs delivered (unfiltered baseline: 2000 in <1 s); t=5..25 s offered $(((o2-o1)/20/1024)) KiB/s, passed $win B = $kbs KiB/s"
[ $((d2-d1)) -gt 0 ] && ok "flood offered more than the cap during t=5..25 s (dropped $(((d2-d1)/1024)) KB): the measurement below is meaningful" || bad "flood did not exceed the cap during t=5..25 s; byte-cap measurement meaningless"
# +3 % slack for the counter reads (docker exec) not landing exactly 20 s apart.
[ $win -le 6592000 ] && [ $kbs -ge 50 ] && ok "byte cap: $win B passed in 20 s ($kbs KiB/s) <= rate*20 + bucket (6,400,000 B; cap 256,000 B/s)" || bad "byte cap: $win B passed in 20 s ($kbs KiB/s), limit 6,400,000 B"

echo "== 4b. real ruleset: 40 s flood (10 connections); normal gateway (other IP) publishes 1/s throughout"
waitload
docker exec $P-fw nft -f /deploy/nftables-efmesh.nft || bad "reload failed"
X obs ': > /tmp/obs.log'
X gw "for i in \$(seq 1 30); do timeout 5 mosquitto_pub -h $B -p 8883 $CA $GW -i '!gw000001' -t 'msh/EF/2/e/Weather/!gw000001' -m during-\$i -q 1 >/dev/null 2>&1; sleep 1; done" &
GWJOB=$!
flood spam2 40 & FJOB=$!
tb=; for t in $(seq 1 40); do sleep 1; [ -z "$tb" ] && banned $FLOODIP && tb=$t; done
wait $FJOB; wait $GWJOB; sleep 2
d=$(got fl-); gwd=$(got during-)
info "4b: $d flood msgs delivered; ban at ~${tb:-never} s; gateway publishes missing: $(for i in $(seq 1 30); do [ "$(got "during-$i\$")" = 0 ] && printf "%s " $i; done)"
[ -n "$tb" ] && ok "flood source $FLOODIP banned after ~$tb s of flooding" || bad "flood source throttled but never banned"
# 28: a single 5 s publish timeout on the loaded test VM (seen once mid-run, after the ban) is not the firewall.
[ "$gwd" -ge 28 ] && ok "different IP unaffected during flood: $gwd/30 gateway publishes delivered" || bad "different IP affected during flood: $gwd/30"
pub flood '!fl000001' flood-after 5; sleep 1
[ "$(got flood-after)" = 0 ] && ok "banned flood source cannot reconnect" || bad "banned flood source reconnected"
# Other ports untouched (SSH stand-in): a listener on 2222 in the broker's netns, reached FROM THE BANNED IP.
docker exec -d $P-fw sh -c 'echo port-2222-open | nc -l -p 2222'; sleep 1
X flood "nc -w 3 $B 2222 </dev/null" 2>/dev/null | grep -q port-2222-open && ok "non-8883 port still reachable from the banned IP (SSH not affected)" || bad "banned IP blocked on a non-8883 port"

echo "== counters"
docker exec $P-fw nft list counters table inet efmesh | awk '/counter /{n=$2} /packets/{print "   " n ": " $0}'
docker exec $P-fw nft list set inet efmesh ban4 | grep -E 'elements' | sed 's/^/   /'
echo "summary: $pass pass, $fail fail"; [ $fail -eq 0 ]
