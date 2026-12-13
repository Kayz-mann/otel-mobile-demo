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

# Killing `flutter run` leaves its children orphaned: the wrapper spawns a
# VM service and a development service that outlive it. Walk the tree and
# kill leaves first, while the parent links still exist.
kill_tree() {
  local pid=$1 child
  for child in $(pgrep -P "$pid" 2>/dev/null); do
    kill_tree "$child"
  done
  kill "$pid" 2>/dev/null || true
}

for arg in "$@"; do
  case "$arg" in
    --down)
      echo "==> stopping"
      # Both pidfiles are only trusted when the pid is still alive and still
      # looks like the process we started. A reused pid must not be killed.
      if [ -f .demo-app.pid ]; then
        app_pid=$(cat .demo-app.pid)
        if kill -0 "$app_pid" 2>/dev/null &&
           ps -p "$app_pid" -o command= 2>/dev/null | grep -q flutter; then
          kill_tree "$app_pid"
          echo "    stopped the Flutter app (pid $app_pid)"
        fi
        rm -f .demo-app.pid
      fi
      if [ -f .demo-backend.pid ]; then
        be_pid=$(cat .demo-backend.pid)
        if kill -0 "$be_pid" 2>/dev/null &&
           ps -p "$be_pid" -o command= 2>/dev/null | grep -q 'bin/server.dart'; then
          kill_tree "$be_pid"
          echo "    stopped the backend (pid $be_pid)"
        fi
        rm -f .demo-backend.pid
      fi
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
STARTED_BACKEND=false
if curl -fsS -o /dev/null --max-time 2 "$BACKEND_URL/accounts" 2>/dev/null; then
  echo "==> backend already running, reusing it"
else
  STARTED_BACKEND=true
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

# Only ever stop a backend this invocation started. A second run that reused
# an existing one must not kill it on the way out.
stop_backend() {
  if [ "$STARTED_BACKEND" = true ] && [ -f .demo-backend.pid ]; then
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
  # Prefer a booted simulator. Never auto-pick a device: a physical phone may
  # be attached, and `flutter run` with several devices would prompt — or
  # worse, install on hardware nobody asked about. With no simulator booted we
  # fall through to Flutter's own picker so the choice stays with the user.
  DEVICE="${DEVICE:-}"
  if [ -z "$DEVICE" ] && command -v xcrun >/dev/null 2>&1; then
    DEVICE=$(xcrun simctl list devices booted 2>/dev/null \
      | sed -n 's/.*(\([0-9A-F-]\{36\}\)) (Booted).*/\1/p' | head -1)
  fi

  if [ -n "$DEVICE" ]; then
    echo "==> running the Flutter app on $DEVICE (Ctrl-C to quit)"
  else
    echo "==> no booted simulator; Flutter will ask which device to use"
  fi

  cd app
  TOKENS=()
  [ -f newrelic-tokens.json ] && TOKENS=(--dart-define-from-file=newrelic-tokens.json)
  # exec replaces this shell, keeping the pid, so $$ is about to be the
  # flutter process. Recorded here so --down can stop this app and no other.
  echo $$ > ../.demo-app.pid
  if [ -n "$DEVICE" ]; then
    exec flutter run -d "$DEVICE" "${TOKENS[@]}"
  else
    exec flutter run "${TOKENS[@]}"
  fi
else
  echo "==> following the backend (Ctrl-C to stop it; Docker keeps running)"
  tail -f backend.log
fi
