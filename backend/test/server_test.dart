// Copyright (c) 2026 Kayode Balogun.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart';
import 'package:test/test.dart';

void main() {
  // Not 8080 — the demo server usually already holds that port.
  const port = '8099';
  const host = 'http://127.0.0.1:$port';
  late Process p;

  setUp(() async {
    p = await Process.start(
      'dart',
      ['run', 'bin/server.dart'],
      environment: {'PORT': port},
    );
    // Drain the pipes so a full buffer can never block the child.
    unawaited(p.stdout.drain<void>());
    unawaited(p.stderr.drain<void>());

    // Poll the health endpoint rather than trusting the first stdout line:
    // SDK logging can win that race, and the server is not yet bound then.
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (DateTime.now().isBefore(deadline)) {
      try {
        final probe = await get(Uri.parse('$host/health'))
            .timeout(const Duration(seconds: 1));
        if (probe.statusCode == 200) return;
      } catch (_) {
        // not listening yet
      }
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    fail('backend did not start on port $port');
  });

  // Must await the exit: without it the next setUp races the dying process
  // for the port and fails to bind.
  tearDown(() async {
    p.kill();
    await p.exitCode;
  });

  test('health check responds', () async {
    final response = await get(Uri.parse('$host/health'));
    expect(response.statusCode, 200);
  });

  test('login completes, or fails the way the vendor makes it fail', () async {
    final response = await post(
      Uri.parse('$host/login'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({'username': 'demo.user', 'password': 'secret'}),
    );
    // 503 is the simulated identity-provider timeout, which is a valid outcome.
    expect(response.statusCode, anyOf(200, 503));
    if (response.statusCode == 200) {
      expect(jsonDecode(response.body)['status'], 'ok');
    }
  });

  test('accounts returns a list', () async {
    final response = await get(Uri.parse('$host/accounts'));
    expect(response.statusCode, 200);
    expect(jsonDecode(response.body)['accounts'], isA<List>());
  });

  test('transfer completes, or is rejected for funds', () async {
    final response = await post(
      Uri.parse('$host/transfer'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({'amount': 25000, 'to': '0123456789'}),
    );
    expect(response.statusCode, anyOf(200, 422));
  });

  test('unknown route is a 404', () async {
    final response = await get(Uri.parse('$host/foobar'));
    expect(response.statusCode, 404);
  });
}
