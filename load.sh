#!/usr/bin/env bash
# Generates demo traffic so the dashboards have something to show.
# Usage: ./load.sh [requests]   (default 60)
set -u
N=${1:-60}
BASE=${BASE:-http://localhost:8080}
VERSIONS=("3.0.109" "3.0.110")
TIERS=("high" "mid" "low")
NETS=("wifi" "4g" "3g")

echo "sending $N request batches to $BASE ..."
for i in $(seq 1 "$N"); do
  v=${VERSIONS[$((RANDOM % 2))]}
  t=${TIERS[$((RANDOM % 3))]}
  n=${NETS[$((RANDOM % 3))]}
  H=(-H "content-type: application/json" -H "x-app-version: $v" -H "x-device-tier: $t" -H "x-network-type: $n" -H "x-client-kind: loadgen")

  curl -s -o /dev/null "${H[@]}" -X POST "$BASE/login" \
       -d '{"username":"demo.user","password":"never-recorded"}' &
  curl -s -o /dev/null "${H[@]}" "$BASE/accounts" &
  curl -s -o /dev/null "${H[@]}" -X POST "$BASE/transfer" \
       -d '{"amount":25000,"to":"0123456789"}' &
  wait
  printf '.'
done
echo
echo "done — traces at http://localhost:3200, metrics at http://localhost:9090"
