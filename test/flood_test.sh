#!/bin/sh
H=efm-broker; CA="--cafile /certs/server.crt --insecure"; GW="-u efgw -P $(cat /t/.efgw.pw)"; OBS="-u observer -P $(cat /t/.observer.pw)"
mosquitto_sub -h $H -p 8883 $CA $OBS -t 'msh/#' > /tmp/obs.log 2>&1 & O=$!; sleep 1
# 20,000 x 200-byte publishes from ONE client, QoS 0, as fast as possible
P=$(head -c 600 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 200); awk -v p="$P" 'BEGIN{while(i++<20000)print p}' > /tmp/lines
s=$(date +%s); mosquitto_pub -h $H -p 8883 $CA $GW -i spammer -t 'msh/EF/2/e/MediumFast/!f100d000' -l < /tmp/lines; e=$(date +%s)
echo "flood: 20000 msgs sent in $((e-s)) s"
sleep 2; echo "observer received: $(wc -l < /tmp/obs.log)"
# broker still serves a normal gateway afterwards (positive control)
mosquitto_pub -h $H -p 8883 $CA $GW -i '!gw000001' -t 'msg/none' -m x >/dev/null 2>&1
mosquitto_pub -h $H -p 8883 $CA $GW -i '!gw000001' -t 'msh/EF/2/e/Weather/!gw000001' -m after-flood
sleep 1; grep -c after-flood /tmp/obs.log | sed 's/^/post-flood normal publish delivered: /'
# oversize payload (> max_packet_size 1024) is refused
mosquitto_pub -h $H -p 8883 $CA $GW -i '!gw000002' -t 'msh/EF/2/e/Weather/!gw000002' -m "$(head -c 1500 /dev/zero | tr '\0' A)" ; sleep 1
grep -c AAAAAAAAAA /tmp/obs.log | sed 's/^/oversize delivered (want 0): /'
kill $O
