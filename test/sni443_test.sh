#!/bin/sh
# Port-443 fallback for camp gateways (README section 6): haproxy SNI router in TCP mode (config/haproxy.cfg),
# TLS passed through to mosquitto's internal camp listener 8885 for SNI camp-mqtt.<domain>, everything else to the
# placeholder site (config/site/). Runs on the Docker host (macOS + Colima); private network efmsni-net; every
# container, the network and the run dir are removed on exit. Test domain: local.test.
#
#   efmsni-broker  eclipse-mosquitto:2 with config/ (real mosquitto.conf + acl; 8885 bound to 127.0.0.1). Holds the
#                  DNS aliases camp-mqtt.local.test, local.test, www.local.test, other.local.test (the router
#                  shares its network namespace, as on the VPS where both run on one host)
#   efmsni-site    nginx:alpine with config/site/ and a throwaway site cert (CN efmesh-site-test, made here)
#   efmsni-router  haproxy:3.2-alpine with config/haproxy.cfg on :443, IN THE BROKER'S NETNS, so it reaches the
#                  internal camp listener as 127.0.0.1:8885 (the config's default)
#   efmsni-fw      alpine + nftables in the same netns: deploy/nftables-efmesh.nft loaded there (443 rules, and
#                  the 8885 loopback-only drop); also runs a decoy listener on the broker's own address:8885 to
#                  prove that nftables alone keeps 8885 unreachable from outside
#   efmsni-ingest  the ingest login on 8883 (as the real ingest does), subscribed to msh/EF and msh/EFT; plus a
#                  test-only observer (reads msh/#) for the "nothing leaked" checks
#   efmsni-cli     ONE address: positive control, refusals, 30 camp gateways on 443
#   efmsni-cap     a second address that tries 70 camp connections (haproxy per-source cap 64)
#   efmsni-web     curl client (nginx:alpine image) for the HTTPS / SNI routing checks
#
# The camp client verifies the broker certificate against certs/server.crt by hostname (no --insecure), so the
# positive control also proves the SAN camp-mqtt.local.test is on the cert mosquitto serves through haproxy.
# Usage: sh test/sni443_test.sh        (exit 0 = all checks passed)
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT=$(pwd)
P=efmsni; NET=$P-net; MOSQ=eclipse-mosquitto:2; HAP=haproxy:3.2-alpine; WEB=nginx:alpine; IMG=efm-nft-tools:1
B=$P-broker; DOM=local.test; CAMPH=camp-mqtt.$DOM
NGW=30; NCAP=70; CAPMAX=64
pass=0; fail=0
ok(){ echo "PASS $1"; pass=$((pass+1)); }; bad(){ echo "FAIL $1"; fail=$((fail+1)); }; info(){ echo "INFO $1"; }
# Shared Mac: start a container only while the 1-min load is < 12 (checked right before every docker run).
waitload(){ i=0; while :; do l=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print int($2)}'); [ -z "$l" ] && return 0
  [ "$l" -lt 12 ] && return 0; i=$((i+1)); [ $i -gt 40 ] && { echo "ABORT: load $l >= 12 for 20 min"; exit 3; }
  echo "load $l >= 12, waiting 30 s"; sleep 30; done; }
drun(){ waitload; docker run "$@"; }
# Shared Mac (Colima VM 1 GiB): every container has an explicit --memory; this suite's total stays under 450 MB.
mem(){ case $1 in cli) echo 112m;; cap) echo 128m;; *) echo 24m;; esac; }   # broker 48 + site 24 + router 48 + fw 24 + ingest 24 + cli 112 + cap 128 + web 24 = 432 MB
CS="$B $P-site $P-router $P-fw $P-ingest $P-cli $P-cap $P-web"
cleanup(){ docker rm -f $CS >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; [ -n "$RUN" ] && rm -rf "$RUN"; }
RUN=; cleanup; RUN=$(mktemp -d "$ROOT/.run-nft.XXXXXX") && chmod 755 "$RUN" || exit 2; trap cleanup EXIT INT TERM

# Throwaway site certificate (the real site gets its own, e.g. from ACME). Never committed; removed on exit.
mkdir -p "$RUN/site" && printf '[req]\ndistinguished_name=dn\n[dn]\n[v3]\nsubjectAltName=DNS:%s,DNS:www.%s,DNS:other.%s\nbasicConstraints=critical,CA:TRUE\n' \
  $DOM $DOM $DOM > "$RUN/site.cnf"
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 2 -subj /CN=efmesh-site-test \
  -config "$RUN/site.cnf" -extensions v3 -keyout "$RUN/site/site.key" -out "$RUN/site/site.crt" >/dev/null 2>&1 || { echo "openssl failed"; exit 2; }
chmod 644 "$RUN/site/"*
sed -e 's#^acl_file .*#acl_file /x/acl#' -e 's#^password_file /mosquitto/config/passwd$#password_file /x/passwd#' config/mosquitto.conf > "$RUN/mosquitto.conf"
. test/testacl.sh; mk_test_acl "$RUN/acl"; mk_test_passwd "$RUN/passwd"   # + test-only observer and fake camp ids

docker image inspect $IMG >/dev/null 2>&1 || { waitload; printf 'FROM alpine:3.22\nRUN apk add --no-cache nftables\n' | docker build -q -t $IMG - >/dev/null; } || exit 2
docker network create $NET >/dev/null || exit 2
drun -d --name $B --memory 48m --network $NET --network-alias $CAMPH --network-alias $DOM --network-alias www.$DOM \
  --network-alias other.$DOM -v "$ROOT/config:/mosquitto/config:ro" -v "$ROOT/certs:/mosquitto/certs:ro" \
  -v "$RUN:/x:ro" $MOSQ mosquitto -c /x/mosquitto.conf >/dev/null || exit 2
drun -d --name $P-site --memory 24m --network $NET -v "$ROOT/config/site/nginx.conf:/etc/nginx/conf.d/default.conf:ro" \
  -v "$ROOT/config/site/index.html:/usr/share/efmesh-site/index.html:ro" -v "$RUN/site:/etc/efmesh-site:ro" $WEB >/dev/null || exit 2
sleep 1
drun -d --name $P-router --memory 48m --network container:$B -e CAMP_SNI=$CAMPH -e SITE_ADDR=$P-site:8443 \
  -v "$ROOT/config/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" $HAP >/dev/null || exit 2
drun -d --name $P-fw --memory 24m --network container:$B --cap-add NET_ADMIN -v "$ROOT/deploy:/deploy:ro" $IMG sleep 1200 >/dev/null || exit 2
for c in ingest cli cap; do
  drun -d --name $P-$c --memory $(mem $c) --network $NET -v "$ROOT/test:/t:ro" -v "$ROOT/certs:/certs:ro" $MOSQ sleep 1200 >/dev/null || exit 2
done
drun -d --name $P-web --memory 24m --network $NET -v "$RUN/site:/site:ro" $WEB sleep 1200 >/dev/null || exit 2
ip(){ docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $P-$1; }
RIP=$(ip broker); CLIIP=$(ip cli); CAPIP=$(ip cap)
echo "router+broker $RIP  site $(ip site)  cli $CLIIP  cap $CAPIP"
sleep 2
docker ps --format '{{.Names}}' | grep -qx $P-router || { echo "haproxy did not start:"; docker logs $P-router 2>&1 | tail -5; exit 1; }
X(){ c=$1; shift; docker exec $P-$c sh -c "$*"; }
CAMP='-u camp-sherwood -P $(cat /t/.camp.pw)'; GW='-u efgw -P $(cat /t/.efgw.pw)'; ING='-u ingest -P $(cat /t/.ingest.pw)'
VER="--cafile /certs/server.crt"            # verify chain AND hostname
INS="--cafile /certs/server.crt --insecure" # for the wrong-hostname cases (the client would refuse the cert first)
X ingest "nohup mosquitto_sub -h $B -p 8883 $INS $ING -t 'msh/EF/2/e/+/+' -t 'msh/EFT/2/e/+/+' -v > /tmp/in.log 2>&1 &"
X ingest "nohup mosquitto_sub -h $B -p 8883 $INS -u observer -P \$(cat /t/.observer.pw) -t 'msh/#' -v > /tmp/obs.log 2>&1 &"
sleep 2
seen(){ X ingest "grep -c -- '$1' /tmp/obs.log || true" 2>/dev/null; }
got(){ X ingest "grep -c -- '$1' /tmp/in.log || true" 2>/dev/null; }
# cpub443 <host> <id> <payload> [extra opts]: camp login, port 443, TLS verified unless opts say otherwise
cpub443(){ X cli "timeout 10 mosquitto_pub -h $1 -p 443 ${4:-$VER} $CAMP -i '$2' -t 'msh/EFT/2/e/MediumFast/$2' -m '$3' -q 1" 2>&1; }
counter(){ docker exec $P-fw nft list counter inet efmesh $1 | awk '/packets/{print $2}'; }
estab(){ X $1 "awk '\$3 ~ /:01BB\$/ && \$4==\"01\"' /proc/net/tcp | wc -l" 2>/dev/null | tr -d ' '; }
gws(){ X ingest "grep -o 'msh/EFT/2/e/MediumFast/!$1[0-9]* $1-' /tmp/in.log | sort -u | wc -l" 2>/dev/null | tr -d ' '; }

echo "== 0. controls (no firewall yet)"
X cli "timeout 10 mosquitto_pub -h $B -p 8884 $INS $CAMP -i '!ca000001' -t 'msh/EFT/2/e/MediumFast/!ca000001' -m ctl-8884 -q 1" >/dev/null 2>&1; sleep 1
[ "$(got ctl-8884)" -ge 1 ] && ok "control: camp login on 8884 direct -> ingest" || { bad "camp->ingest pipeline broken; nothing below is meaningful"; exit 1; }
cpub443 $CAMPH '!ca443001' ctl-443-pre >/dev/null; sleep 1
[ "$(got ctl-443-pre)" -ge 1 ] && ok "POSITIVE CONTROL: camp login via SNI $CAMPH:443 (cert verified by hostname) -> msh/EFT -> ingest" \
  || { bad "camp via 443 did not reach ingest; nothing below is meaningful"; docker logs $P-router 2>&1 | tail -5; exit 1; }
# 8885 is internal: the camp login straight to the broker's address:8885 must not connect (bound to 127.0.0.1).
out=$(X cli "timeout 8 mosquitto_pub -h $B -p 8885 $INS $CAMP -i '!ca885001' -t 'msh/EFT/2/e/MediumFast/!ca885001' -m direct-8885 -q 1" 2>&1); sleep 1
[ "$(got direct-8885)" = 0 ] && echo "$out" | grep -q -i -E 'refused|error|timed out' && ok "8885 unreachable from another host (listener bound to 127.0.0.1): $(echo "$out" | head -1)" \
  || bad "LEAK: camp login reached 8885 directly from $CLIIP ('$out')"
# Decoy on the broker's own address:8885 (as if the bind were changed): reachable now, before nftables, which
# proves the probe below can see an open 8885 at all.
docker exec -d $P-fw nc -lk -s $RIP -p 8885 -e echo decoy-8885; sleep 1
v=$(X cli "nc -w 3 $RIP 8885 </dev/null" 2>&1)
[ "$v" = decoy-8885 ] && ok "control: a listener on $RIP:8885 is reachable without the firewall" || { bad "decoy 8885 control failed ('$v'): the nft 8885 check below would be meaningless"; exit 1; }

echo "== 1. load the nftables ruleset in the router's netns (443 rules)"
waitload
docker exec $P-fw nft -f /deploy/nftables-efmesh.nft || { bad "ruleset failed to load"; exit 1; }
cpub443 $CAMPH '!ca443001' ctl-443-post >/dev/null; sleep 1
[ "$(got ctl-443-post)" -ge 1 ] && ok "camp via 443 still reaches ingest with the firewall loaded (haproxy -> lo:8885 allowed)" || bad "camp via 443 blocked by the firewall"
v=$(X cli "nc -w 3 $RIP 8885 </dev/null" 2>&1); d=$(counter internal_drop)
[ "$v" != decoy-8885 ] && [ "$d" -ge 1 ] && ok "nftables drops 8885 from outside even with a listener on $RIP:8885 (internal_drop $d)" \
  || bad "LEAK: 8885 reachable from $CLIIP with the firewall loaded ('$v', internal_drop $d)"
docker exec $P-fw pkill nc >/dev/null 2>&1
for t in MediumFast forest-chat Weather; do X cli "timeout 10 mosquitto_pub -h $CAMPH -p 443 $VER $CAMP -i '!ca443002' -t 'msh/EFT/2/e/$t/!ca443002' -m ch-$t -q 1" >/dev/null 2>&1; done
X cli "timeout 10 mosquitto_pub -h $CAMPH -p 443 $VER $CAMP -i '!ca443002' -t 'msh/EF/2/e/MediumFast/!ca443002' -m camp443-to-public -q 1" >/dev/null 2>&1
X cli "timeout 10 mosquitto_pub -h $CAMPH -p 443 $VER $CAMP -i '!ca443002' -t 'msh/EFT/2/e/PKI/!ca443002' -m camp443-pki -q 1" >/dev/null 2>&1
sleep 1
n=0; for t in MediumFast forest-chat Weather; do [ "$(got ch-$t)" -ge 1 ] && n=$((n+1)); done
[ $n = 3 ] && ok "camp via 443 writes all 3 msh/EFT channels (same ACL as 8884)" || bad "only $n/3 msh/EFT channels delivered via 443"
[ "$(seen camp443-to-public)" = 0 ] && ok "camp via 443 cannot write the public root msh/EF" || bad "LEAK: camp via 443 wrote msh/EF"
[ "$(seen camp443-pki)" = 0 ] && ok "camp via 443 cannot write msh/EFT PKI (test observer reading msh/# saw nothing)" || bad "LEAK: camp443-pki received"

echo "== 2. other logins on the camp hostname are refused (8885 reads passwd-camp only)"
out=$(X cli "timeout 10 mosquitto_pub -h $CAMPH -p 443 $VER $GW -i '!gw443001' -t 'msh/EF/2/e/MediumFast/!gw443001' -m efgw-on-443 -q 1" 2>&1); sleep 1
echo "$out" | grep -q -i -E 'not authori|refused' && [ "$(seen efgw-on-443)" = 0 ] && ok "public efgw login refused on $CAMPH:443 ($(echo "$out" | head -1))" \
  || bad "efgw on $CAMPH:443 not refused: '$out', received $(got efgw-on-443)"
out=$(X cli "timeout 10 mosquitto_pub -h $CAMPH -p 443 $VER $ING -t 'msh/x' -m x -q 1" 2>&1)
echo "$out" | grep -q -i -E 'not authori|refused' && ok "ingest login refused on $CAMPH:443" || bad "ingest on $CAMPH:443 not refused: '$out'"
out=$(X cli "timeout 10 mosquitto_pub -h $CAMPH -p 443 $VER -t 'msh/EFT/2/e/MediumFast/!x' -m anon-443 -q 1" 2>&1)
echo "$out" | grep -q -i -E 'not authori|refused' && ok "anonymous refused on $CAMPH:443" || bad "anonymous on $CAMPH:443 not refused: '$out'"
out=$(X cli "timeout 10 mosquitto_pub -h $CAMPH -p 443 $VER -u camp-sherwood -P wrong -t 'msh/EFT/2/e/MediumFast/!x' -m x -q 1" 2>&1)
echo "$out" | grep -q -i -E 'not authori|refused' && ok "wrong camp password refused on $CAMPH:443" || bad "wrong camp password on 443 not refused: '$out'"

echo "== 3. wrong SNI / no SNI / no TLS reach the web site, never mosquitto"
cpub443 other.$DOM '!ca443003' camp-wrong-sni "$INS" >/dev/null; cpub443 $DOM '!ca443003' camp-site-sni "$INS" >/dev/null
cpub443 $RIP '!ca443003' camp-ip-sni "$INS" >/dev/null; sleep 1
[ "$(seen camp-wrong-sni)$(seen camp-site-sni)$(seen camp-ip-sni)" = 000 ] && ok "camp login with SNI other.$DOM / $DOM / an IP reaches no broker (nothing received)" \
  || bad "camp publish with a non-camp SNI got through"
v=$(X web "curl -sv -k --max-time 10 https://other.$DOM/ 2>&1")
echo "$v" | grep -q 'subject: CN=efmesh-site-test' && echo "$v" | grep -q efmesh-site-placeholder && ok "SNI other.$DOM -> site (site cert, placeholder page)" \
  || bad "SNI other.$DOM did not reach the site: $(echo "$v" | grep -E 'subject:|HTTP/' | head -2)"
v=$(X web "curl -sv -k --max-time 10 https://$RIP/ 2>&1")
echo "$v" | grep -q 'subject: CN=efmesh-site-test' && echo "$v" | grep -q efmesh-site-placeholder && ok "no SNI (https://$RIP/, curl sends none for an IP) -> site" \
  || bad "no-SNI request did not reach the site: $(echo "$v" | grep -E 'subject:|HTTP/' | head -2)"
v=$(X web "curl -s --max-time 12 http://$DOM:443/ 2>&1")
echo "$v" | grep -q -i 'plain HTTP request was sent to HTTPS port' && ok "plain HTTP (no TLS) on 443 -> site after the 5 s inspect delay (nginx 400)" \
  || bad "plain HTTP on 443 not handled by the site: $(echo "$v" | head -c 120)"
v=$(X web "curl -sv -k --max-time 10 https://$CAMPH/ 2>&1")
echo "$v" | grep -q 'subject: CN=mqtt.local.test' && ! echo "$v" | grep -q efmesh-site-placeholder && ok "SNI $CAMPH -> mosquitto (broker cert), never the site" \
  || bad "SNI $CAMPH did not reach mosquitto: $(echo "$v" | grep -E 'subject:' | head -1)"

echo "== 4. HTTPS GET to the site hostname (cert verified)"
for h in $DOM www.$DOM; do
  c=$(X web "curl -s -o /tmp/b -w '%{http_code}' --cacert /site/site.crt --max-time 10 https://$h/; grep -c efmesh-site-placeholder /tmp/b")
  [ "$c" = "$(printf '200\n1')" ] || [ "$c" = "2001" ] && ok "GET https://$h/ -> 200 placeholder, cert verified" || bad "GET https://$h/ -> '$c'"
done

echo "== 5. $NGW camp gateways behind ONE address ($CLIIP) on $CAMPH:443: each holds a connection, publishes every 2 s"
waitload
X ingest ': > /tmp/in.log'
docker exec -d -e H=$CAMPH -e N=$NGW $P-cli sh -c '
for k in $(seq 1 $N); do id=$(printf "!sg%06d" $k)
  ( i=0; while [ $i -lt 90 ]; do echo "sg-$k-$i"; i=$((i+1)); sleep 2; done ) | timeout 190 mosquitto_pub -h $H -p 443 \
    --cafile /certs/server.crt -u camp-sherwood -P "$(cat /t/.camp.pw)" -i "$id" -t "msh/EFT/2/e/MediumFast/$id" -l -q 1 >/dev/null 2>&1 &
done'
sleep 14
e=$(estab cli); g=$(gws sg)
info "t=14 s: $e established to 443 from $CLIIP; $g/$NGW gateways delivered"
[ "$e" = "$NGW" ] && ok "all $NGW camp connections from one address up on 443 (haproxy cap 64, nft 443 cap 1024)" || bad "only $e/$NGW connections established"
[ "$g" = "$NGW" ] && ok "all $NGW camp gateways publish via 443 (ingest saw every one)" || bad "only $g/$NGW gateways delivered via 443"
info "nft 443 counters: conncap $(counter web_conncap_drop) connrate $(counter web_connrate_drop) throttle $(counter web_throttle_drop)"
[ "$(counter web_conncap_drop)$(counter web_connrate_drop)$(counter web_throttle_drop)" = 000 ] && ok "no nft 443 drops for $NGW camps (no bans exist on 443)" || bad "nft 443 dropped honest camp traffic"

echo "== 6. haproxy per-source cap for the camp hostname: $NCAP held connections from $CAPIP, at most $CAPMAX get through"
docker exec -d -e H=$CAMPH -e N=$NCAP $P-cap sh -c '
for k in $(seq 1 $N); do id=$(printf "!cp%06d" $k)
  ( i=0; while [ $i -lt 30 ]; do echo "cp-$k-$i"; i=$((i+1)); sleep 2; done ) | timeout 70 mosquitto_pub -h $H -p 443 \
    --cafile /certs/server.crt -u camp-sherwood -P "$(cat /t/.camp.pw)" -i "$id" -t "msh/EFT/2/e/MediumFast/$id" -l -q 1 >/dev/null 2>&1 &
done'
sleep 12
info "cap: tcp states to 443 $(X cap "awk '\$3 ~ /:01BB\$/{print \$4}' /proc/net/tcp | sort | uniq -c | tr '\n' ' '"); mosquitto_pub processes $(X cap 'pgrep mosquitto_pub | wc -l' | tr -d ' ') (refused ones keep retrying)"
e=$(estab cap); g=$(gws cp); e2=$(estab cli); g2=$(gws sg)
info "t=12 s: $e established from $CAPIP, $g distinct gateways delivered; $CLIIP still has $e2 up"
[ "$e" = "$CAPMAX" ] && ok "haproxy held $CAPIP at $CAPMAX concurrent camp connections (the other $((NCAP-CAPMAX)) closed)" || bad "$CAPIP has $e connections up (want $CAPMAX)"
[ "$g" -le "$CAPMAX" ] && [ "$g" -ge $((CAPMAX-2)) ] && ok "$g gateways from $CAPIP delivered (<= $CAPMAX)" || bad "$g gateways from $CAPIP delivered (want ~$CAPMAX)"
[ "$e2" = "$NGW" ] && ok "the other address's $NGW camp connections are unaffected (per-source limit)" || bad "$CLIIP dropped to $e2"
v=$(X web "curl -s -k --max-time 10 https://$DOM/")
echo "$v" | grep -q efmesh-site-placeholder && ok "site still served while the camp route refuses $CAPIP" || bad "site not served during the cap test"

echo "== router warnings/errors:"; docker logs $P-router 2>&1 | grep -v -i 'proxy .* started' | sed 's/^/   /' | head -10
echo "summary: $pass pass, $fail fail"; [ $fail -eq 0 ]
