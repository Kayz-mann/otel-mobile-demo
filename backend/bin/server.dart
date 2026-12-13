// Copyright (c) 2026 Kayode Balogun.
//
// A deliberately small banking-shaped backend whose only purpose is to
// produce realistic traces. The login endpoint reproduces the fan-out
// described in the observability paper: one consolidated client call that
// hides several server-side dependencies, one of which is slow.

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:backend/telemetry.dart';
import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as io;
import 'package:shelf_router/shelf_router.dart';

final _rng = Random();

/// Simulates work taking [base] ms plus up to [jitter] ms.
Future<void> _work(int base, int jitter) =>
    Future<void>.delayed(Duration(milliseconds: base + _rng.nextInt(jitter)));

String _journeyFor(String route) => switch (route) {
      '/login' => 'login',
      '/transfer' => 'transfer',
      '/accounts' => 'accounts',
      _ => 'other',
    };

/// Starts a SERVER span for every request, parented to the client's span
/// when the caller sent a `traceparent` header.
Middleware tracing() => (innerHandler) => (Request request) async {
      final headers = <String, String>{};
      request.headers.forEach((k, v) => headers[k.toLowerCase()] = v);

      final parent =
          propagator.extract(Context.current, headers, HeaderGetter(headers));
      final route = '/${request.url.path}';

      return traced(
        '${request.method} $route',
        (span) async {
          final response = await innerHandler(request);
          span.setIntAttribute('http.response.status_code', response.statusCode);
          if (response.statusCode >= 500) {
            span.setStatus(
                SpanStatusCode.Error, 'HTTP ${response.statusCode}');
          }
          return response;
        },
        kind: SpanKind.server,
        parent: parent,
        attributes: {
          'http.request.method': request.method,
          'http.route': route,
          'url.path': request.requestedUri.path,
          'acme.journey': _journeyFor(route),
          // Client-supplied slicing dimensions — none of them identify a user.
          'app.version': headers['x-app-version'] ?? 'unknown',
          'device.tier': headers['x-device-tier'] ?? 'unknown',
          'network.type': headers['x-network-type'] ?? 'unknown',
          // Lets dashboards compare like with like: the app's own
          // requests against the load generator's, never mixed.
          'client.kind': headers['x-client-kind'] ?? 'unknown',
        },
      );
    };

/// POST /login — the journey from section 4 of the paper.
Future<Response> _login(Request request) async {
  final raw = await request.readAsString();
  final body = raw.isEmpty
      ? <String, dynamic>{}
      : jsonDecode(raw) as Map<String, dynamic>;

  // body['password'] exists and is deliberately never recorded anywhere.
  final username = (body['username'] as String?) ?? '';

  await traced('auth.validate_credentials', (span) async {
    // The LENGTH of the username is safe; the username itself is not.
    span.setIntAttribute('auth.username.length', username.length);
    await _work(90, 60);
  });

  // The villain of the piece: a third-party identity lookup that the
  // consolidated /login endpoint hides from the client.
  final failed = await traced<bool>(
    'vendor.identity_lookup',
    (span) async {
      span.setStringAttribute('peer.service', 'identity-vendor');
      span.setStringAttribute('vendor.name', 'identity-sandbox');
      final ms = 1100 + _rng.nextInt(700);
      await Future<void>.delayed(Duration(milliseconds: ms));
      span.setIntAttribute('vendor.latency_ms', ms);

      final down = _rng.nextDouble() < 0.06;
      if (down) {
        span.setStatus(SpanStatusCode.Error, 'vendor timeout');
        span.addEventNow('vendor.timeout');
      }
      return down;
    },
    kind: SpanKind.client,
  );

  if (failed) {
    return Response(503,
        body: jsonEncode({'error': 'identity provider unavailable'}),
        headers: {'content-type': 'application/json'});
  }

  // These two run concurrently on the server — the trace shows that clearly.
  await Future.wait([
    traced('device.check', (_) => _work(70, 50)),
    traced('limits.fetch', (_) => _work(50, 40)),
  ]);

  return Response.ok(
    jsonEncode({'status': 'ok', 'session': 'demo-session'}),
    headers: {'content-type': 'application/json'},
  );
}

/// GET /accounts — fast and boring, which is the point of comparison.
Future<Response> _accounts(Request request) async {
  await traced('core_banking.fetch_accounts', (span) async {
    span.setStringAttribute('peer.service', 'core-banking');
    await _work(140, 120);
  });
  return Response.ok(
    jsonEncode({
      'accounts': [
        {'name': 'Current', 'last4': '4417', 'balance': 182350.55},
        {'name': 'Savings', 'last4': '9023', 'balance': 940120.00},
      ]
    }),
    headers: {'content-type': 'application/json'},
  );
}

/// POST /transfer — occasionally fails, so the error-rate panel has data.
Future<Response> _transfer(Request request) async {
  final raw = await request.readAsString();
  final body = raw.isEmpty
      ? <String, dynamic>{}
      : jsonDecode(raw) as Map<String, dynamic>;
  final amount = (body['amount'] as num?)?.toDouble() ?? 0;

  await traced('transfer.validate', (span) async {
    // Amount is a business figure, not an identifier — safe to record.
    span.setDoubleAttribute('transfer.amount', amount);
    await _work(30, 30);
  });

  final insufficient = await traced<bool>(
    'core_banking.debit',
    (span) async {
      span.setStringAttribute('peer.service', 'core-banking');
      await _work(240, 180);
      final bad = _rng.nextDouble() < 0.09;
      if (bad) span.setStatus(SpanStatusCode.Error, 'insufficient funds');
      return bad;
    },
    kind: SpanKind.client,
  );

  if (insufficient) {
    return Response(422,
        body: jsonEncode({'error': 'insufficient funds'}),
        headers: {'content-type': 'application/json'});
  }

  await traced('notification.send', (span) async {
    span.setStringAttribute('peer.service', 'notification-service');
    await _work(50, 60);
  });

  return Response.ok(jsonEncode({'status': 'completed'}),
      headers: {'content-type': 'application/json'});
}

Future<void> main() async {
  final collector = Platform.environment['OTEL_COLLECTOR'] ??
      'http://localhost:4318';

  await initTelemetry(
    serviceName: 'acme-backend',
    collectorEndpoint: collector,
  );

  final router = Router()
    ..post('/login', _login)
    ..get('/accounts', _accounts)
    ..post('/transfer', _transfer)
    ..get('/health', (Request _) => Response.ok('ok'));

  final handler = const Pipeline()
      .addMiddleware(logRequests())
      .addMiddleware(tracing())
      .addHandler(router.call);

  final port = int.parse(Platform.environment['PORT'] ?? '8080');
  final server = await io.serve(handler, InternetAddress.anyIPv4, port);
  stdout.writeln('acme-backend listening on http://localhost:${server.port}');
  stdout.writeln('exporting spans to $collector');
}
