#!/usr/bin/env bash
# Copyright (c) 2026 Kayode Balogun.
#
# Brings the whole demo up with one command: observability stack, backend,
# and traffic. Works from any directory.
#
#   ./demo.sh              stack + backend + 50 requests, then follow the backend
#   ./demo.sh 200          same, with 200 requests
#   ./demo.sh --app        stack + backend, then run the Flutter app
#   ./demo.sh --down       stop everything

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

COLLECTOR=acme-otel-collector
BACKEND_URL=http://localhost:8080
REQUESTS=50
RUN_APP=false

for arg in "$@"; do
  case "$arg" in
    --down)
      echo "==> stopping"
      # The backend is ours only if the pidfile is live; never kill a stray :8080.
      [ -f .demo-backend.pid ] && kill "$(cat .demo-backend.pid)" 2>/dev/null || true
      rm -f .demo-backend.pid
      docker compose down
      exit 0 ;;
    --app)  RUN_APP=true ;;
    ''|*[!0-9]*) echo "unknown argument: $arg" >&2; exit 2 ;;
    *)      REQUESTS="$arg" ;;
  esac
done

# New Relic export is opt-in: the overlay is only added when .env has a key.
COMPOSE=(docker compose -f docker-compose.yml)
if [ -f .env ] && grep -qE '^NEW_RELIC_LICENSE_KEY=.+' .env; then
  COMPOSE+=(-f docker-compose.newrelic.yml)
  echo "==> New Relic export enabled (.env has a licence key)"
else
  echo "==> local only (no licence key in .env; see .env.example)"
fi

echo "==> starting Tempo, Prometheus and the Collector"
"${COMPOSE[@]}" up -d

printf '==> waiting for the Collector '
for _ in $(seq 1 60); do
  if docker logs "$COLLECTOR" 2>&1 | grep -q "Everything is ready"; then
    echo "ready"; break
  fi
  printf '.'; sleep 1
done

# Reuse a backend that is already up rather than failing on the bound port.
if curl -fsS -o /dev/null --max-time 2 "$BACKEND_URL/accounts" 2>/dev/null; then
  echo "==> backend already running, reusing it"
else
  echo "==> starting the backend"
  ( cd backend && exec dart run bin/server.dart ) > backend.log 2>&1 &
  echo $! > .demo-backend.pid
  printf '==> waiting for the backend '
  for _ in $(seq 1 60); do
    if curl -fsS -o /dev/null --max-time 2 "$BACKEND_URL/accounts" 2>/dev/null; then
      echo "ready"; break
    fi
    printf '.'; sleep 1
  done
fi

stop_backend() {
  if [ -f .demo-backend.pid ]; then
    kill "$(cat .demo-backend.pid)" 2>/dev/null || true
    rm -f .demo-backend.pid
  fi
}
trap stop_backend EXIT

echo "==> sending $REQUESTS request batches"
./load.sh "$REQUESTS"

cat <<EOF

  Traces      http://localhost:3200   (Tempo)
  Metrics     http://localhost:9090   (Prometheus)
  Backend     $BACKEND_URL
  Logs        backend.log

  Try:  curl -s 'http://localhost:9090/api/v1/query' \\
          --data-urlencode 'query=histogram_quantile(0.95, sum by (span_name, le) (rate(acme_duration_milliseconds_bucket[5m])))'

  Stop everything:  ./demo.sh --down

EOF

if [ "$RUN_APP" = true ]; then
  echo "==> running the Flutter app (Ctrl-C to quit)"
  cd app
  if [ -f newrelic-tokens.json ]; then
    exec flutter run --dart-define-from-file=newrelic-tokens.json
  else
    exec flutter run
  fi
else
  echo "==> following the backend (Ctrl-C to stop it; Docker keeps running)"
  tail -f backend.log
fi
