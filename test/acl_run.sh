#!/bin/sh
# Host-side runner for the in-container broker tests (test/acl_test.sh, test/flood_test.sh). Starts the broker
# (real config/ + a test-only "observer" that reads msh/#) as efm-broker on a private network efm-test, runs the
# script in a client container, removes everything afterwards.
# Usage: sh test/acl_run.sh [acl_test.sh|flood_test.sh]
set -u
cd "$(dirname "$0")/.." || exit 2
ROOT=$(pwd); T=${1:-acl_test.sh}; MOSQ=eclipse-mosquitto:2; NET=efm-test
waitload(){ i=0; while :; do l=$(sysctl -n vm.loadavg 2>/dev/null | awk '{print int($2)}'); [ -z "$l" ] && return 0
  [ "$l" -lt 12 ] && return 0; i=$((i+1)); [ $i -gt 40 ] && { echo "ABORT: load $l >= 12 for 20 min"; exit 3; }
  echo "load $l >= 12, waiting 30 s"; sleep 30; done; }
cleanup(){ docker rm -f efm-broker efm-client >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; [ -n "$RUN" ] && rm -rf "$RUN"; }
RUN=; cleanup; RUN=$(mktemp -d "$ROOT/.run-nft.XXXXXX") && chmod 755 "$RUN" || exit 2; trap cleanup EXIT INT TERM
sed -e 's#^acl_file .*#acl_file /x/acl#' -e 's#^password_file /mosquitto/config/passwd$#password_file /x/passwd#' config/mosquitto.conf > "$RUN/mosquitto.conf"
. test/testacl.sh; mk_test_acl "$RUN/acl"; mk_test_passwd "$RUN/passwd"   # + test-only observer and fake camp ids
# Shared Mac (Colima VM 1 GiB): every container has an explicit --memory; total 112 MB.
waitload
docker network create $NET >/dev/null || exit 2
docker run -d --name efm-broker --memory 48m --network $NET -v "$ROOT/config:/mosquitto/config:ro" -v "$ROOT/certs:/mosquitto/certs:ro" \
  -v "$RUN:/x:ro" $MOSQ mosquitto -c /x/mosquitto.conf >/dev/null || exit 2
sleep 1
waitload
docker run --name efm-client --memory 64m --network $NET -v "$ROOT/test:/t:ro" -v "$ROOT/certs:/certs:ro" $MOSQ sh /t/$T; rc=$?
echo "broker warnings/errors:"; docker logs efm-broker 2>&1 | sed 's/^/   /'
exit $rc
