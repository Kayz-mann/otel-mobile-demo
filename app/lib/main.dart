// Copyright (c) 2026 Kayode Balogun.
//
// A two-screen demo client. Tapping "Sign in" produces a client span that
// becomes the ROOT of a trace which continues into the Dart backend and on
// into its simulated third-party dependencies.

import 'dart:convert';
import 'dart:io' show Platform;

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';
import 'package:flutter/material.dart';
// Config is NOT re-exported by newrelic_mobile.dart; it needs its own import.
import 'package:newrelic_mobile/config.dart';
import 'package:newrelic_mobile/newrelic_mobile.dart';
import 'package:newrelic_mobile/newrelic_navigation_observer.dart';

import 'export_health.dart';
import 'telemetry.dart';

// ---------------------------------------------------------------------------
// New Relic mobile agent
// ---------------------------------------------------------------------------
// This runs ALONGSIDE the OpenTelemetry instrumentation, not instead of it.
// OTel answers "where did the journey spend its time, across phone and
// server". The New Relic agent adds what OTel does not give us on mobile:
// native crash reports, ANR detection and the mobile product UI.
//
// Tokens are per platform and supplied at build time, so the demo still runs
// with no New Relic account at all:
//
//   flutter run --dart-define=NEW_RELIC_IOS_TOKEN=... \
//               --dart-define=NEW_RELIC_ANDROID_TOKEN=...
//
// These are MOBILE APP TOKENS. They are not the ingest licence key the
// Collector uses, and not a NRAK- user key.
const _iosToken = String.fromEnvironment('NEW_RELIC_IOS_TOKEN');
const _androidToken = String.fromEnvironment('NEW_RELIC_ANDROID_TOKEN');

String get _newRelicToken {
  if (Platform.isIOS) return _iosToken;
  if (Platform.isAndroid) return _androidToken;
  return ''; // macOS/desktop: the agent has no implementation, stay off.
}

/// Deliberately not the package's defaults. See README, "What the agent is
/// allowed to collect" — the agent reports straight to New Relic and does NOT
/// pass through the Collector, so the `attributes/redact` safety net that
/// protects every other path does not apply to anything enabled here.
Config _newRelicConfig(String token) => Config(
      accessToken: token,

      // OFF. Defaults to true. On an error it uploads the HTTP response body,
      // which for /accounts is account numbers and balances.
      httpResponseBodyCaptureEnabled: false,

      // OFF. Defaults to true. Turns every print() into an analytics event,
      // so any future debug print of a token or PAN would be shipped.
      printStatementAsEventsEnabled: false,

      // OFF. Defaults to true. The agent would inject its own distributed
      // trace headers into the same requests the OTel propagator writes
      // `traceparent` on. Until that is verified not to overwrite ours, it
      // stays off: the phone-to-backend trace join is the whole demo.
      distributedTracingEnabled: false,

      // The reason for adding the agent in the first place.
      crashReportingEnabled: true,
      interactionTracingEnabled: true,

      // Request timings and failures, without bodies.
      httpInstrumentationEnabled: true,
      networkRequestEnabled: true,
      networkErrorRequestEnabled: true,
      analyticsEventEnabled: true,

      webViewInstrumentation: true,
      loggingEnabled: true,
    );

Future<void> main() async {
  // Platform checks need no bindings, so this is safe before initialisation.
  final token = _newRelicToken;

  if (token.isEmpty) {
    // No token supplied: run exactly as before, OpenTelemetry only.
    WidgetsFlutterBinding.ensureInitialized();
    await initTelemetry();
    runApp(const DemoApp());
    return;
  }

  // NewrelicMobile.start() calls WidgetsFlutterBinding.ensureInitialized()
  // itself, inside the guarded zone it creates. Initialising the bindings
  // before this point binds them to the ROOT zone, and the runApp below then
  // fires in a different zone — which Flutter reports as "Zone mismatch".
  // So every piece of initialisation has to happen inside this callback.
  NewrelicMobile.instance.start(
    _newRelicConfig(token),
    () async {
      await initTelemetry();
      runApp(const DemoApp(newRelicEnabled: true));
    },
  );
}

class DemoApp extends StatelessWidget {
  const DemoApp({super.key, this.newRelicEnabled = false});

  /// Whether the New Relic agent started. Only then is its navigation
  /// observer attached, so the widget tests and the no-token path build the
  /// same tree they always did.
  final bool newRelicEnabled;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'acme OTel demo',
      debugShowCheckedModeBanner: false,
      navigatorObservers: [
        if (newRelicEnabled) NewRelicNavigationObserver(),
      ],
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFF0B6E6B),
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: const Color(0xFFF3F6F8),
      ),
      home: const LoginScreen(),
    );
  }
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _username = TextEditingController(text: 'demo.user');
  final _password = TextEditingController(text: 'never-recorded');

  bool _busy = false;
  String? _batchProgress;
  String? _message;
  bool _failed = false;
  int? _elapsedMs;

  @override
  void initState() {
    super.initState();
    recordScreenView('LoginScreen');
  }

  /// Runs one full login journey and emits its trace.
  Future<void> _performJourney() async {
    setState(() {
      _message = null;
      _elapsedMs = null;
    });

    final stopwatch = Stopwatch()..start();
    final tracer = OTel.tracer();

    // The root span of the whole journey, started on the phone.
    final journey = tracer.startSpan(
      'login journey',
      kind: SpanKind.client,
      attributes: Attributes.of({
        'acme.journey': 'login',
        'screen.name': 'LoginScreen',
      }),
    );

    try {
      await tracer.withSpanAsync(journey, () async {
        // NOTE: _password.text is sent in the request body and is NEVER
        // placed on a span, logged, or used as an attribute. Only the
        // username LENGTH is recorded, server-side.
        final response = await tracedRequest(
          'POST',
          '/login',
          body: {
            'username': _username.text,
            'password': _password.text,
          },
        );

        if (response.statusCode == 200) {
          // Rendering is part of what the customer waits for, so it belongs
          // inside the journey span too.
          final render = tracer.startSpan('render home screen');
          await Future<void>.delayed(const Duration(milliseconds: 160));
          render.end();

          final accounts = await tracedRequest('GET', '/accounts');
          final decoded =
              jsonDecode(accounts.body) as Map<String, dynamic>;
          final count = (decoded['accounts'] as List).length;

          journey.setStringAttribute('login.outcome', 'success');
          setState(() {
            _failed = false;
            _message = 'Signed in — $count accounts loaded';
          });
        } else {
          journey.setStringAttribute('login.outcome', 'failed');
          journey.setStatus(
              SpanStatusCode.Error, 'login failed ${response.statusCode}');
          setState(() {
            _failed = true;
            _message =
                'Sign-in unavailable (HTTP ${response.statusCode}) — the '
                'identity provider timed out';
          });
        }
      });
    } catch (e) {
      journey.setStatus(SpanStatusCode.Error, e.toString());
      setState(() {
        _failed = true;
        _message = 'Could not reach the backend: $e';
      });
    } finally {
      stopwatch.stop();
      journey.setIntAttribute('journey.duration_ms', stopwatch.elapsedMilliseconds);
      journey.end();
      setState(() => _elapsedMs = stopwatch.elapsedMilliseconds);
    }
  }

  Future<void> _signIn() async {
    setState(() => _busy = true);
    try {
      await _performJourney();
    } finally {
      setState(() => _busy = false);
    }
  }

  /// Runs several journeys back to back. Rate-based panels read over a
  /// window, so they need a stream of journeys, not a single tap, before
  /// they show anything.
  Future<void> _runBatch() async {
    const runs = 10;
    setState(() => _busy = true);
    try {
      for (var i = 1; i <= runs; i++) {
        setState(() => _batchProgress = '$i of $runs');
        await _performJourney();
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
    } finally {
      setState(() {
        _busy = false;
        _batchProgress = null;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Scaffold(
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text('acme',
                    style: theme.textTheme.displaySmall?.copyWith(
                      fontWeight: FontWeight.w700,
                      color: const Color(0xFF16304F),
                    )),
                const SizedBox(height: 4),
                Text('OpenTelemetry demo client',
                    style: theme.textTheme.bodyMedium
                        ?.copyWith(color: Colors.black54)),
                const SizedBox(height: 32),
                TextField(
                  controller: _username,
                  decoration: const InputDecoration(
                    labelText: 'Username',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: _password,
                  obscureText: true,
                  decoration: const InputDecoration(
                    labelText: 'Password',
                    helperText: 'Never recorded on a span',
                    border: OutlineInputBorder(),
                  ),
                ),
                const SizedBox(height: 22),
                FilledButton(
                  onPressed: _busy ? null : _signIn,
                  style: FilledButton.styleFrom(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    backgroundColor: const Color(0xFF0B6E6B),
                  ),
                  child: _busy
                      ? const SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(
                              strokeWidth: 2, color: Colors.white),
                        )
                      : const Text('Sign in'),
                ),
                const SizedBox(height: 8),
                TextButton(
                  onPressed: _busy ? null : _runBatch,
                  child: Text(_batchProgress == null
                      ? 'Run 10 journeys'
                      : 'Running $_batchProgress...'),
                ),
                const SizedBox(height: 12),
                if (_elapsedMs != null)
                  Text('Journey took ${_elapsedMs}ms',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall
                          ?.copyWith(color: Colors.black54)),
                if (_message != null) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: _failed
                          ? const Color(0xFFFDECEA)
                          : const Color(0xFFE8F3F2),
                      borderRadius: BorderRadius.circular(6),
                      border: Border(
                        left: BorderSide(
                          width: 3,
                          color: _failed
                              ? const Color(0xFFB4443C)
                              : const Color(0xFF0B6E6B),
                        ),
                      ),
                    ),
                    child: Text(_message!,
                        style: theme.textTheme.bodySmall),
                  ),
                ],
                const SizedBox(height: 24),
                const ExportHealthBar(),
                const SizedBox(height: 12),
                Text(
                  'Each tap emits a trace: phone → backend → vendor.\n'
                  'Query Tempo at localhost:3200 to see it.',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall
                      ?.copyWith(color: Colors.black38),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}


/// Shows whether spans are actually reaching the Collector.
///
/// An app with a broken exporter behaves exactly like an idle one — the
/// screen responds, requests succeed, and no telemetry arrives. This makes
/// the difference visible on the device instead of only in the backend.
class ExportHealthBar extends StatelessWidget {
  /// Creates the indicator.
  const ExportHealthBar({super.key});

  @override
  Widget build(BuildContext context) {
    final health = ExportHealth.instance;
    final theme = Theme.of(context);

    return ValueListenableBuilder<int>(
      valueListenable: health.failed,
      builder: (context, failed, _) {
        return ValueListenableBuilder<int>(
          valueListenable: health.exported,
          builder: (context, exported, _) {
            final broken = failed > 0;
            final colour =
                broken ? const Color(0xFFB4443C) : const Color(0xFF0B6E6B);
            String unit(int n) => n == 1 ? 'span' : 'spans';
            final label = broken
                ? '$failed ${unit(failed)} dropped · $exported exported'
                : exported == 0
                    ? 'No spans exported yet'
                    : '$exported ${unit(exported)} exported';

            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      broken
                          ? Icons.error_outline
                          : exported == 0
                              ? Icons.remove_circle_outline
                              : Icons.check_circle_outline,
                      size: 15,
                      color: exported == 0 && !broken
                          ? Colors.black26
                          : colour,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      label,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: exported == 0 && !broken
                            ? Colors.black38
                            : colour,
                        fontWeight:
                            broken ? FontWeight.w600 : FontWeight.w400,
                      ),
                    ),
                  ],
                ),
                if (broken)
                  ValueListenableBuilder<String?>(
                    valueListenable: health.lastError,
                    builder: (context, error, _) => error == null
                        ? const SizedBox.shrink()
                        : Padding(
                            padding: const EdgeInsets.only(top: 4),
                            child: Text(
                              error,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: theme.textTheme.bodySmall
                                  ?.copyWith(color: Colors.black38),
                            ),
                          ),
                  ),
              ],
            );
          },
        );
      },
    );
  }
}
