# otel-mobile-demo

End-to-end OpenTelemetry tracing across a mobile app and its backend: a Flutter
client and a Dart server, joined into a single trace, with traces in Tempo, RED
metrics in Prometheus, and New Relic as an optional extra destination.

It exists to show something server-side monitoring cannot: **a login that the
backend reports as 1.64 s but the customer experiences as 2.00 s.** The missing
360 ms is real, reproducible here, and invisible to every server metric — it is
the render and the follow-up call that happen after the server considers itself
done.

The services are named `acme-*` throughout. That is a fictional company, not a
real one.

```
  Flutter app                Dart backend              Collector            Backends
  acme-mobile-app            acme-backend
  ───────────────            ────────────              ─────────            ────────
  login journey   ──OTLP──▶  POST /login    ──OTLP──▶  sampling    ──────▶  Tempo      (traces)
   └ POST /login              ├ auth.validate_credentials  redaction  ──▶  Prometheus (metrics)
      traceparent ───────────▶├ vendor.identity_lookup ←── the slow one
                              ├ device.check            routing       ──▶  New Relic  (optional)
                              └ limits.fetch
```

The `traceparent` header is the whole trick: the client injects it, the server
extracts it, and the two halves become **one trace**.

| Exporting normally | Export failing |
| --- | --- |
| ![The app with telemetry flowing](docs/app-exporting.png) | ![The app with the Collector stopped](docs/app-export-failing.png) |

The right-hand shot is the point of `export_health.dart`: the journey completed
in 1987 ms and the user is signed in, while 38 spans went nowhere. Without that
red line the two screens are indistinguishable.

## Requirements

- Docker Desktop (running)
- Dart SDK 3.9+ and Flutter 3.47+

## Run it

One command brings up the stack, starts the backend, and sends traffic:

```bash
./demo.sh
```

Then `./demo.sh --app` to run the Flutter app too, `./demo.sh 200` to send more
traffic, and `./demo.sh --down` to stop everything — stack, backend and app,
including the VM and development services `flutter run` leaves behind. It is safe to re-run: an
already-running backend is reused rather than fought over, and New Relic export
turns itself on only when `.env` holds a licence key.

The steps below are the same thing by hand, if you would rather see the parts.

**1. Start the observability stack**

```bash
cd otel-demo && docker compose up -d
```

**2. Start the backend**

```bash
cd otel-demo/backend && dart run bin/server.dart
```

**3. Generate traffic** — either the load script, the Flutter app, or both

```bash
cd otel-demo && ./load.sh 50
```

```bash
cd otel-demo/app && flutter run
```

`load.sh` only exercises the server, so the client-side figures stay empty
until the app sends journeys. Tap **Run 10 journeys** in the app to fill them —
they read a rate over a window, so one tap is not enough to register.

**4. Query it**

Prometheus serves its own UI for the metric queries below:

```bash
open http://localhost:9090/graph
```

Tempo has no UI. Query it over its API — see step 3 of the walkthrough for a
ready-made TraceQL call.

## The demo, in six steps

Walk these in order; each builds on the one before. The PromQL
below is what the dashboard panels used to run — paste it into
<http://localhost:9090/graph>.

1. **"Which journey is worst?"** — rank every endpoint by real p95. `/login`
   sits at roughly 2,000 ms against `/accounts` at 250 ms. Nobody had to guess.

   ```promql
   histogram_quantile(0.95, sum by (http_route, le) (
     rate(acme_duration_milliseconds_bucket{service_name="acme-backend", http_route!="/health"}[5m])))
   ```

2. **"Why is it worst?"** — break the consolidated endpoint into its
   server-side parts. `vendor.identity_lookup` is ~2 s of the ~2 s. The other
   three spans together are a rounding error.

   ```promql
   histogram_quantile(0.95, sum by (span_name, le) (
     rate(acme_duration_milliseconds_bucket{service_name="acme-backend"}[5m])))
   ```

3. **"Prove it on one real request."** — pull a slow trace out of Tempo and
   read its waterfall: the phone's span, the HTTP call, the server span and
   each dependency, with the vendor call as one long bar. This is what ends
   the "is it the app or the backend" argument.

   ```bash
   curl -s -G http://localhost:3200/api/search \
     --data-urlencode 'q={resource.service.name="acme-backend" && duration > 1s}' \
     --data-urlencode "start=$(($(date +%s) - 900))" \
     --data-urlencode "end=$(date +%s)" | python3 -m json.tool | head -40
   ```

   Then fetch one by ID with `curl -s http://localhost:3200/api/traces/<traceID>`.

4. **"What does the customer actually experience?"** — the client-side
   question, and the one that justifies instrumenting the app at all. Compare
   the customer's real wait against what the server spends handling the
   request. The gap runs around **360 ms, roughly 18% of the wait** — network,
   render and the follow-up accounts call, none of it visible server-side.

   Use exact means, not quantiles: differencing two quantiles measures your
   bucket widths rather than your data.

   ```promql
   # customer wait (tap to usable screen)
   sum(rate(acme_duration_milliseconds_sum{service_name="acme-mobile-app", span_name="login journey"}[5m]))
   / sum(rate(acme_duration_milliseconds_count{service_name="acme-mobile-app", span_name="login journey"}[5m]))

   # server handling, app traffic only
   sum(rate(acme_duration_milliseconds_sum{service_name="acme-backend", span_name="POST /login", client_kind="mobile-app"}[5m]))
   / sum(rate(acme_duration_milliseconds_count{service_name="acme-backend", span_name="POST /login", client_kind="mobile-app"}[5m]))
   ```

   The `client_kind="mobile-app"` filter matters: without it the server series
   also covers `load.sh` traffic, and the two sides describe different
   populations.

5. **"What does it cost us?"** — the vendor fails about 6% of the time, and
   every one of those is a customer who could not sign in.

   ```promql
   sum by (http_route) (rate(acme_calls_total{service_name="acme-backend", status_code="STATUS_CODE_ERROR"}[5m]))
   / sum by (http_route) (rate(acme_calls_total{service_name="acme-backend"}[5m]))
   ```

6. **"What would we do about it?"** — the data makes the options concrete:
   cache the lookup, make it asynchronous, split the consolidated endpoint so
   the client renders first, or take the numbers to the vendor. That is an
   architecture and commercial decision, now with a figure attached.

## Running against New Relic

An overlay on the base stack, and the point of the exercise: the app and the
backend do not change at all. They keep exporting OTLP to the Collector
on `localhost:4318`. Only the Collector learns a new destination.

That includes the Flutter client. Its spans — `login journey`, `render home
screen` — reach New Relic through the Collector like everything else, with no
New Relic code in the app.

### Which key

New Relic has three kinds of credential and they are not interchangeable.
Picking the wrong one is the most common way to lose an afternoon here.

| Key | Looks like | Used for |
|---|---|---|
| **Ingest (license)** | 40 chars, ends `NRAL` | **OTLP ingest — this is the one the Collector needs** |
| User / personal API | starts `NRAK-` | NerdGraph and the REST API. Rejected by the OTLP endpoint |
| Mobile app token | per platform | the `newrelic_mobile` Flutter agent only |

Create the right one under **API keys -> Create a key -> Ingest - License**.

### Setup

```bash
cp .env.example .env
```

Fill in `NEW_RELIC_LICENSE_KEY` and, if your account is in the EU region,
change `NEW_RELIC_OTLP_ENDPOINT` to `https://otlp.eu01.nr-data.net`.

```bash
docker compose -f docker-compose.yml -f docker-compose.newrelic.yml up -d
```

The local Tempo and Prometheus keep running and keep working, so you can show
the same traces in both and let the room compare them.

### Checking it arrived

```bash
docker compose logs otel-collector | grep -iE "newrelic|401|403|Unauthorized"
```

Silence is good. A 403 almost always means a `NRAK-` user key ended up in
`NEW_RELIC_LICENSE_KEY`.

In New Relic, look under **APM & Services** for `acme-backend` and
`acme-mobile-app`, which come from the `service.name` resource attribute the
two SDKs already set.

### A note on temporality

New Relic's metric model is delta-based; the `spanmetrics` connector emits
cumulative sums because that is what Prometheus needs. The overlay therefore
runs a second metrics pipeline with `cumulativetodelta` on the New Relic branch
only, so the local Prometheus metrics are unaffected. If New Relic rate and
duration charts ever look doubled or sawtoothed, that processor is the first
thing to look at.

### The New Relic mobile agent

The OTLP path above gives New Relic the same traces and RED metrics as the
local stack, from the Collector. It does not give you New Relic's *mobile*
product — native crash reports, ANR detection, the mobile UI. That needs the
`newrelic_mobile` agent, which is wired into the app and runs **alongside**
the OpenTelemetry instrumentation rather than replacing it.

It is off unless you supply a token, so the demo still runs with no New Relic
account. Tokens live in `app/newrelic-tokens.json`, which is gitignored:

```json
{
  "NEW_RELIC_IOS_TOKEN": "...",
  "NEW_RELIC_ANDROID_TOKEN": ""
}
```

```bash
flutter run --dart-define-from-file=newrelic-tokens.json
```

A blank token simply leaves the agent off on that platform.

**Do not initialise anything before `NewrelicMobile.start()`.** It calls
`WidgetsFlutterBinding.ensureInitialized()` inside its own guarded zone, so
initialising the bindings beforehand binds them to the root zone and `runApp`
then throws `Zone mismatch` on launch. `initTelemetry()` therefore runs inside
the agent's callback, not before it.

To confirm the agent is actually reporting, watch the simulator's native log
for its collector connection — nothing appears in the Flutter console:

```bash
xcrun simctl spawn booted log show --last 3m --style compact | grep -i newrelic
```

Connections to `mobile-collector.newrelic.com/mobile/v5/connect` with no 401
or 403 lines mean the token was accepted.

These are **mobile app tokens**, a third kind of credential: not the ingest
licence key the Collector uses, and not a `NRAK-` user key. iOS and Android
have separate tokens. Get them from **Add data -> Mobile** in New Relic.

#### What the agent is allowed to collect

This is the part that needed a decision rather than a copy-paste, and it is
worth understanding before this pattern goes near the real acme app.

**The agent reports directly to New Relic. It does not pass through the
Collector.** Every other path in this project is covered by the
`attributes/redact` processor, which strips `pin`, `otp`, `password`,
`account_number` and the rest no matter what an app build puts on a span.
That safety net does not exist for this agent. Whatever it collects, it sends.

Three of the package's defaults are therefore turned off in
`app/lib/main.dart`:

| Setting | Default | Here | Why |
|---|---|---|---|
| `httpResponseBodyCaptureEnabled` | `true` | **`false`** | Uploads HTTP response bodies on errors. For `/accounts` that is account numbers and balances |
| `printStatementAsEventsEnabled` | `true` | **`false`** | Turns every `print()` into an analytics event, so any future debug print ships too |
| `distributedTracingEnabled` | `true` | **`false`** | The agent injects its own trace headers into the same requests the OTel propagator writes `traceparent` on. Until it is confirmed it does not overwrite ours, the phone-to-backend trace join wins |

Crash reporting, interaction tracing and network timings are on — those are
the reasons to add the agent at all.

The distributed-tracing one is a deferral, not a verdict. Turn it on, run a
journey, and check in Tempo that the client and server spans still share a
trace ID. If they do, leave it on; New Relic then correlates its own mobile
data with the backend. If they do not, that is your answer.

#### Android

`android/` did not exist in this project — it was created iOS-only — so it was
generated before the agent could be applied. The Gradle wiring is the Kotlin
DSL equivalent of the Groovy snippets in New Relic's docs, since the current
Flutter template uses `.kts`:

```kotlin
// android/settings.gradle.kts
id("com.newrelic.agent.android") version "7.8.2" apply false

// android/app/build.gradle.kts
id("com.newrelic.agent.android")
```

## Knowing when the client goes dark

A broken exporter and an idle app look identical from the outside: no spans
arrive either way. The server keeps reporting, dashboards stay green, and
nothing says the phone has stopped talking.

The app counts what actually leaves the device and shows it under the
buttons:

- `No spans exported yet` — nothing has run
- `41 spans exported` — the pipeline is working
- `38 spans dropped - 1 exported` — plus the error, when export is failing

To see the failing state, stop the Collector and run a journey:

```bash
docker stop acme-otel-collector
```

The journey still completes and the UI still says it signed in, because the
app's own requests are unaffected. Only the indicator shows that the
telemetry went nowhere. Start it again with `docker start
acme-otel-collector` and the next batch exports normally.

This is `CountingSpanExporter` in `app/lib/export_health.dart`, a wrapper
around the real OTLP exporter. It rethrows, so the SDK's retry and drop
behaviour is unchanged - it observes, it does not intervene.

## Data protection

The demo implements two-layer redaction, because it is the
first thing Compliance asks about.

- **In the app and backend** — `safeAttributes()` in
  [`backend/lib/telemetry.dart`](backend/lib/telemetry.dart) drops any blocked
  key before it reaches a span. The login handler records the username's
  *length*, never the username; the password is sent in the request body and
  never touched again.
- **In the Collector** — `attributes/redact` in
  [`collector/config.yaml`](collector/config.yaml) deletes the same keys a
  second time. A mistake in application code still cannot reach a vendor.

Safe to record: screen and journey name, route, status code, duration, app
version, OS version, device tier, network type.

## Why the Collector sits in the middle

Sampling, redaction and routing are configured in `collector/config.yaml` and
take effect on restart. None of it requires an app release. Switching from
Tempo to New Relic or Datadog is a change to the `exporters:` block — the
instrumentation in the app and backend does not move. That is the vendor
neutrality argument, made concrete.

RED metrics come from the Collector's `spanmetrics` connector, so the
dashboards cost no extra instrumentation code.

## Layout

```
otel-demo/
├── docker-compose.yml          Collector, Tempo, Prometheus
├── docker-compose.newrelic.yml overlay: also export to New Relic
├── .env.example                copy to .env, add your New Relic key
├── load.sh                     traffic generator
├── collector/config.yaml       sampling, redaction, routing, spanmetrics
├── collector/newrelic.yaml     merged on top: the New Relic exporter
├── tempo/tempo.yaml            trace storage (Tempo 3.0 schema)
├── prometheus/prometheus.yml   scrapes the Collector
├── backend/
│   ├── lib/telemetry.dart      SDK setup, propagation, attribute allow-list
│   └── bin/server.dart         /login, /accounts, /transfer
└── app/
    ├── lib/telemetry.dart      SDK setup + traceparent injection
    ├── lib/main.dart           login screen + New Relic agent start
    └── android/                generated so the NR Gradle plugin can apply
```

## Notes and gotchas

- **Tempo 3.0 removed `ingester:` and `compactor:`** from its config. A 2.x
  config will not parse. `tempo/tempo.yaml` is already on the 3.0 schema.
- **The Prometheus exporter's `resource_to_telemetry_conversion`** is disabled
  by a feature gate in current Collector builds; the connector's own
  `dimensions:` carry the labels instead.
- **iOS needs `NSAllowsLocalNetworking`** (already set in
  `app/ios/Runner/Info.plist`) or App Transport Security blocks the cleartext
  calls to `localhost`.
- **macOS needs `com.apple.security.network.client`** (already set in both
  entitlements files) or the sandbox blocks all outbound traffic.
- **Changing `spanmetrics` histogram buckets invalidates existing metrics.**
  Prometheus keeps the old `le` series alongside the new ones, and
  `histogram_quantile` over the mix is nonsense (it briefly reported a 4.7 s
  p95 for a 2.4 s journey here). After editing `buckets:`, wipe the metric
  store: `docker compose up -d --force-recreate prometheus`.
- **Don't difference two quantiles.** Bucket boundaries, not the data, decide
  the answer, so `client_p95 - server_p95` measures bucket width. For a gap
  worth reporting use exact means, `rate(..._sum) / rate(..._count)`.
- **Compare like with like.** Server spans carry `client.kind`, set from the
  `x-client-kind` header, so a panel can isolate the app's own requests from
  `load.sh` traffic. Without that filter the two sides describe different
  populations and the difference between them is meaningless.
- **Tempo's tag search is not time-sorted.** `?tags=service.name=...` can return
  older traces first and make a fresh trace look missing. Use a TraceQL query
  with `start`/`end` instead:
  `/api/search?q={resource.service.name="acme-mobile-app"}&start=<epoch>&end=<epoch>`.
- **Client spans arrive a few seconds late.** The `BatchSpanProcessor` flushes on
  a timer, so a trace you just produced on the phone appears in Tempo shortly
  after, not instantly.
- **Dart OTel packages are young.** `dartastic_opentelemetry` 0.12.0 is the one
  with documented OTLP export and W3C propagation; the Flutter wrapper
  `flutterrific_opentelemetry` was deliberately not used, since its dependency
  constraints conflict with the SDK's published version.

## Stopping

```bash
docker compose down -v
```
