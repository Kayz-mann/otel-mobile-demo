// Copyright (c) 2026 Kayode Balogun.
//
// OpenTelemetry wiring for the demo backend.
//
// Everything OTel-specific lives in this file so the business code in
// bin/server.dart stays readable. Two ideas matter here:
//
//   1. Context propagation. The Flutter client sends a `traceparent` header.
//      We extract it so the server span becomes a CHILD of the client span,
//      and the two halves show up as one trace in the trace store.
//
//   2. Attribute hygiene. `safeAttributes` is the allow-list. Nothing that
//      could identify a customer is ever put on a span.

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';

/// Reads W3C trace-context headers off an incoming request.
class HeaderGetter implements TextMapGetter<String> {
  HeaderGetter(this.headers);

  final Map<String, String> headers;

  @override
  String? get(String key) => headers[key.toLowerCase()];

  @override
  Iterable<String> keys() => headers.keys;
}

/// Writes W3C trace-context headers onto an outgoing request.
class HeaderSetter extends TextMapSetter<String> {
  HeaderSetter(this.headers);

  final Map<String, String> headers;

  @override
  void set(String key, String value) => headers[key] = value;
}

final propagator = W3CTraceContextPropagator();

/// Boots the SDK and points it at the local OpenTelemetry Collector.
Future<void> initTelemetry({
  required String serviceName,
  required String collectorEndpoint,
}) async {
  await OTel.initialize(
    serviceName: serviceName,
    serviceVersion: '1.0.0',
    endpoint: collectorEndpoint,
    enableMetrics: false,
    enableLogs: false,
    spanProcessor: BatchSpanProcessor(
      OtlpHttpSpanExporter(
        OtlpHttpExporterConfig(endpoint: collectorEndpoint),
      ),
    ),
  );
}

/// The attribute allow-list from section 7 of the observability paper.
///
/// Anything not on this list never reaches a span. The Collector deletes
/// these keys a second time, so a mistake here still cannot leak.
const _blocked = <String>{
  'otp', 'pin', 'password', 'token', 'bvn',
  'account_number', 'card_number', 'cvv', 'phone_number', 'email',
};

Attributes safeAttributes(Map<String, Object> raw) {
  final clean = <String, Object>{};
  raw.forEach((key, value) {
    if (!_blocked.contains(key.toLowerCase())) clean[key] = value;
  });
  return Attributes.of(clean);
}

/// Runs [body] inside a new span, ending it however [body] finishes.
Future<T> traced<T>(
  String name,
  Future<T> Function(Span span) body, {
  SpanKind kind = SpanKind.internal,
  Map<String, Object> attributes = const {},
  Context? parent,
}) async {
  final tracer = OTel.tracer();
  final span = tracer.startSpan(
    name,
    kind: kind,
    context: parent,
    attributes: safeAttributes(attributes),
  );
  try {
    return await tracer.withSpanAsync(span, () => body(span));
  } finally {
    span.end();
  }
}
