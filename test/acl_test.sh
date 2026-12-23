#!/bin/sh
# Runs inside an eclipse-mosquitto container on network efm-test (host side: sh test/acl_run.sh). Broker host: efm-broker.
# Positive control first: an allowed publish MUST reach the observer, else every "denied" result is meaningless.
# Ports: 8883 = public (efgw, ingest, sonoran, test observer); 8884 = trusted camps (camp-* only).
H=efm-broker; P=8883; PC=8884; CA="--cafile /certs/server.crt --insecure"   # self-signed test cert; hostname differs inside docker
GW="-u efgw -P $(cat /t/.efgw.pw)"; OBS="-u observer -P $(cat /t/.observer.pw)"; CAMP="-u camp-sherwood -P $(cat /t/.camp.pw)"
pass=0; fail=0
ok(){ echo "PASS $1"; pass=$((pass+1)); }; bad(){ echo "FAIL $1"; fail=$((fail+1)); }
refused(){ grep -q -i -E "not authori|refused"; }
mosquitto_sub -h $H -p $P $CA $OBS -t 'msh/#' -v > /tmp/obs.log 2>&1 &
OPID=$!; sleep 1
pub(){ mosquitto_pub -h $H -p $P $CA $GW -i "${3:-!gw000001}" -t "$1" -m "$2" -q 1 2>&1; }
cpub(){ mosquitto_pub -h $H -p $PC $CA $CAMP -i "${3:-!ca000001}" -t "$1" -m "$2" -q 1 2>&1; }
pub 'msh/EF/2/e/MediumFast/!gw000001' 'allowed-mf'
pub 'msh/EF/2/e/forest-chat/!gw000001' 'allowed-fc'
pub 'msh/EF/2/e/Weather/!gw000001' 'allowed-wx'
pub 'msh/EF/2/e/PKI/!gw000001' 'denied-pki'
pub 'msh/EF/2/e/Owls/!gw000001' 'denied-squad'
pub 'msh/EF/2/map/' 'denied-map'
pub 'msh/EF/2/json/MediumFast/!gw000001' 'denied-json'
pub 'msh/US/2/e/MediumFast/!gw000001' 'denied-otherroot'
pub 'msh/EF/2/e/MediumFast/!gw000099' 'allowed-otherid' 'MeshtasticAppleMqttProxy-!gw000099-1234'
cpub 'msh/EFT/2/e/MediumFast/!ca000001' allowed-camp
cpub 'msh/EFT/2/e/Weather/!ca000001' allowed-camp-wx
pub 'msh/EFT/2/e/MediumFast/!gw000001' 'denied-public-to-trusted'
cpub 'msh/EFT/2/e/PKI/!ca000001' denied-camp-pki
cpub 'msh/EF/2/e/MediumFast/!ca000001' denied-camp-to-public
# camp login bound to its own gateway id(s) (review M3): another gateway's id is refused, whatever the client id
cpub 'msh/EFT/2/e/MediumFast/!ca0000ff' denied-camp-other-gw '!ca0000ff'
cpub 'msh/EFT/2/e/forest-chat/!ca0000ff' denied-camp-other-gw-fc
cpub 'msh/EFT/2/e/Weather/!gw000001' denied-camp-as-stage-gw '!gw000001'
cpub 'msh/EFT/2/e/forest-chat/!ca000001' allowed-camp-fc
sleep 2; kill $OPID
for m in allowed-mf allowed-fc allowed-wx allowed-otherid allowed-camp allowed-camp-wx allowed-camp-fc; do grep -q "$m\$" /tmp/obs.log && ok "publish accepted: $m" || bad "allowed publish missing: $m"; done
for m in denied-pki denied-squad denied-map denied-json denied-otherroot denied-public-to-trusted denied-camp-pki denied-camp-to-public denied-camp-other-gw denied-camp-other-gw-fc denied-camp-as-stage-gw; do grep -q "$m" /tmp/obs.log && bad "LEAK accepted: $m" || ok "publish dropped: $m"; done
# gateway subscribe must deliver nothing
mosquitto_sub -h $H -p $P $CA $GW -t 'msh/#' -t 'msh/EF/2/e/PKI/+' -t 'msh/EF/2/e/MediumFast/+' -v -W 4 > /tmp/gwsub.log 2>&1 &
sleep 1; pub 'msh/EF/2/e/MediumFast/!gw000002' 'probe-sub' '!gw000002'; sleep 4
grep -q probe-sub /tmp/gwsub.log && bad "gateway login can READ (subscribe delivered)" || ok "gateway login cannot read"
# camp subscribe (8884) must deliver nothing either
mosquitto_sub -h $H -p $PC $CA $CAMP -t 'msh/#' -v -W 4 > /tmp/campsub.log 2>&1 &
sleep 1; cpub 'msh/EFT/2/e/MediumFast/!ca000002' 'probe-campsub' '!ca000002'; sleep 4
grep -q probe-campsub /tmp/campsub.log && bad "camp login can READ (subscribe delivered)" || ok "camp login cannot read"
# port separation: each login works only on its own listener
mosquitto_pub -h $H -p $P $CA $CAMP -i '!ca000001' -t 'msh/EFT/2/e/MediumFast/!ca000001' -m x 2>&1 | refused && ok "camp login refused on public 8883" || bad "camp login accepted on 8883"
mosquitto_pub -h $H -p $PC $CA $GW -t 'msh/EF/2/e/MediumFast/!gw000001' -m x 2>&1 | refused && ok "public efgw login refused on 8884" || bad "efgw accepted on 8884"
mosquitto_pub -h $H -p $PC $CA -u ingest -P "$(cat /t/.ingest.pw)" -t 'msh/x' -m x 2>&1 | refused && ok "ingest login refused on 8884" || bad "ingest accepted on 8884"
# anonymous + wrong password refused, on both ports
for port in $P $PC; do
mosquitto_pub -h $H -p $port $CA -t 'msh/EF/2/e/MediumFast/!x' -m anon 2>&1 | refused && ok "anonymous refused on $port" || bad "anonymous not refused on $port"
done
mosquitto_pub -h $H -p $P $CA -u efgw -P wrong -t 'msh/EF/2/e/MediumFast/!x' -m x 2>&1 | refused && ok "wrong password refused (8883)" || bad "wrong password not refused (8883)"
mosquitto_pub -h $H -p $PC $CA -u camp-sherwood -P wrong -t 'msh/EFT/2/e/MediumFast/!x' -m x 2>&1 | refused && ok "wrong camp password refused (8884)" || bad "wrong camp password not refused (8884)"
# ---- sanitized feed msh/EFS (efmesh-stack README "Broker repo changes"; its `make verify` section 3 does this live):
# ONLY ingest writes msh/EFS; the sonoran login reads ONLY msh/EFS and writes nothing.
ING="-u ingest -P $(cat /t/.ingest.pw)"; SON="-u sonoran -P $(cat /t/.sonoran.pw)"; EFS='msh/EFS/2/e'
rc135(){ grep -q -i "not authori"; }   # MQTT v5 PUBACK reason 135, as printed by mosquitto_pub -V 5
mosquitto_sub -h $H -p $P $CA $OBS -t 'msh/#' -v > /tmp/obs2.log 2>&1 &
O2=$!
# sonoran asks for EVERYTHING, plus explicit raw topics: it may only ever be delivered msh/EFS
mosquitto_sub -h $H -p $P $CA $SON -i sonoran-t -t 'msh/#' -t 'msh/EF/2/e/MediumFast/+' -t 'msh/EFT/2/e/MediumFast/+' -t "$EFS/+/+" -v > /tmp/son.log 2>&1 &
S2=$!; sleep 1
for c in MediumFast forest-chat Weather; do
  mosquitto_pub -h $H -p $P $CA $ING -i ingest-t -t "$EFS/$c/!00707562" -m "efs-ingest-$c" -q 1 2>&1
done
v5(){ mosquitto_pub -V 5 -h $H -p "$1" $CA $2 -i "$3" -t "$4" -m "$5" -q 1 2>&1; }
o=$(v5 $P "$GW" '!gw000001' "$EFS/MediumFast/!00707562" denied-efgw-efs); echo "$o" | rc135 && ok "efgw refused on msh/EFS (135)" || bad "efgw not refused on msh/EFS: $o"
o=$(v5 $PC "$CAMP" '!ca000001' "$EFS/MediumFast/!00707562" denied-camp-efs); echo "$o" | rc135 && ok "camp login refused on msh/EFS (135)" || bad "camp not refused on msh/EFS: $o"
o=$(v5 $PC "$CAMP" '!ca000001' "$EFS/MediumFast/!ca000001" denied-camp-efs-ownid); echo "$o" | rc135 && ok "camp login refused on msh/EFS with its own gateway id (135)" || bad "camp not refused on msh/EFS own id: $o"
o=$(v5 $P "$ING" ingest-t2 "$EFS/Weather/!00707563" allowed-ingest-efs-v5); echo "$o" | rc135 && bad "ingest refused on msh/EFS: $o" || ok "ingest PUBACK on msh/EFS not refused"
o=$(v5 $P "$ING" ingest-t3 'msh/EF/2/e/MediumFast/!00707562' denied-ingest-ef); echo "$o" | rc135 && ok "ingest refused writing raw msh/EF (135)" || bad "ingest may write msh/EF: $o"
for t in "$EFS/MediumFast/!00707562" 'msh/EF/2/e/MediumFast/!gw000001' 'msh/EFT/2/e/MediumFast/!ca000001' 'msh/EFS/2/e/PKI/!00707562'; do
  o=$(v5 $P "$SON" sonoran-w "$t" denied-sonoran-write); echo "$o" | rc135 && ok "sonoran write refused (135): $t" || bad "sonoran may write $t: $o"
done
# raw traffic sonoran must never be delivered while subscribed: public msh/EF and trusted msh/EFT
pub 'msh/EF/2/e/MediumFast/!gw000004' 'raw-ef-for-sonoran' '!gw000004'
cpub 'msh/EFT/2/e/MediumFast/!ca000003' 'raw-eft-for-sonoran' '!ca000003'
sleep 2; kill $O2 $S2
for m in efs-ingest-MediumFast efs-ingest-forest-chat efs-ingest-Weather allowed-ingest-efs-v5 raw-ef-for-sonoran raw-eft-for-sonoran; do
  grep -q "$m\$" /tmp/obs2.log && ok "observer got: $m" || bad "observer missing: $m"; done
for m in denied-efgw-efs denied-camp-efs denied-camp-efs-ownid denied-ingest-ef denied-sonoran-write; do
  grep -q "$m" /tmp/obs2.log && bad "LEAK accepted: $m" || ok "publish dropped: $m"; done
for c in MediumFast forest-chat Weather; do
  grep -q "^$EFS/$c/!00707562 efs-ingest-$c\$" /tmp/son.log && ok "sonoran receives msh/EFS $c (positive control)" || bad "sonoran missed msh/EFS $c"; done
grep -q 'raw-ef-for-sonoran' /tmp/son.log && bad "sonoran was delivered raw msh/EF" || ok "sonoran refused msh/EF (not delivered)"
grep -q 'raw-eft-for-sonoran' /tmp/son.log && bad "sonoran was delivered raw msh/EFT" || ok "sonoran refused msh/EFT (not delivered)"
raw=$(grep -v "^$EFS/" /tmp/son.log | grep '^msh/'); [ -z "$raw" ] && ok "sonoran got only msh/EFS topics" || bad "sonoran got non-EFS: $raw"
mosquitto_pub -h $H -p $PC $CA $SON -t "$EFS/MediumFast/!x" -m x 2>&1 | refused && ok "sonoran login refused on 8884" || bad "sonoran accepted on 8884"
# oversize packet dropped (max_packet_size 1024)
mosquitto_pub -h $H -p $P $CA $GW -t 'msh/EF/2/e/MediumFast/!gw000003' -m "$(head -c 1500 /dev/zero | tr '\0' 'A')" >/dev/null 2>&1
echo "summary: $pass pass, $fail fail"; [ $fail -eq 0 ]
