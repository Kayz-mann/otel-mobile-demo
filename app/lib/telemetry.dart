// Copyright (c) 2026 Kayode Balogun.
//
// Client-side OpenTelemetry for the demo app.
//
// The one line that matters for end-to-end tracing is the `inject` call in
// [tracedRequest]: it writes a W3C `traceparent` header onto the outgoing
// request, which the backend extracts. That is what joins the phone's span
// and the server's spans into a single trace in the trace store.

import 'dart:convert';

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';
import 'package:http/http.dart' as http;

import 'export_health.dart';

/// The Collector, not a vendor. Swapping backends never touches this app.
const collectorEndpoint = String.fromEnvironment(
  'OTEL_COLLECTOR',
  defaultValue: 'http://localhost:4318',
);

const backendBase = String.fromEnvironment(
  'BACKEND_URL',
  defaultValue: 'http://localhost:8080',
);

const appVersion = '3.0.110';

/// Writes trace-context headers onto an outgoing request.
class HeaderSetter extends TextMapSetter<String> {
  HeaderSetter(this.headers);

  final Map<String, String> headers;

  @override
  void set(String key, String value) => headers[key] = value;
}

final _propagator = W3CTraceContextPropagator();

Future<void> initTelemetry() async {
  await OTel.initialize(
    serviceName: 'acme-mobile-app',
    serviceVersion: appVersion,
    endpoint: collectorEndpoint,
    enableMetrics: false,
    enableLogs: false,
    spanProcessor: BatchSpanProcessor(
      // Wrapped so the screen can show whether spans are actually leaving
      // the device. See export_health.dart for why that matters.
      CountingSpanExporter(
        OtlpHttpSpanExporter(
          OtlpHttpExporterConfig(endpoint: collectorEndpoint),
        ),
      ),
    ),
  );
}

/// Safe, non-identifying slicing dimensions. In a real build these come from
/// the device and the build config. Nothing here can identify a customer.
Map<String, String> get _clientHeaders => {
      'content-type': 'application/json',
      'x-app-version': appVersion,
      'x-device-tier': 'high',
      'x-network-type': 'wifi',
      'x-client-kind': 'mobile-app',
    };

/// Performs an HTTP call inside a CLIENT span, propagating trace context.
Future<http.Response> tracedRequest(
  String method,
  String path, {
  Object? body,
}) async {
  final tracer = OTel.tracer();
  final span = tracer.startSpan(
    '$method $path',
    kind: SpanKind.client,
    attributes: Attributes.of({
      'http.request.method': method,
      'url.path': path,
      'app.version': appVersion,
      'device.tier': 'high',
      'network.type': 'wifi',
    }),
  );

  try {
    return await tracer.withSpanAsync(span, () async {
      final headers = _clientHeaders;

      // <<< This is the join. >>>
      _propagator.inject(Context.current, headers, HeaderSetter(headers));

      final uri = Uri.parse('$backendBase$path');
      final response = method == 'POST'
          ? await http.post(uri, headers: headers, body: jsonEncode(body ?? {}))
          : await http.get(uri, headers: headers);

      span.setIntAttribute('http.response.status_code', response.statusCode);
      if (response.statusCode >= 400) {
        span.setStatus(SpanStatusCode.Error, 'HTTP ${response.statusCode}');
      }
      return response;
    });
  } finally {
    span.end();
  }
}

/// Records that a screen was shown. This is the data that answers "where do
/// customers stop using a feature" — same pipeline, no extra analytics SDK.
void recordScreenView(String screenName) {
  OTel.tracer()
      .startSpan(
        'screen.view',
        attributes: Attributes.of({
          'screen.name': screenName,
          'app.version': appVersion,
        }),
      )
      .end();
}
