// Copyright (c) 2026 Kayode Balogun.
//
// Export health for the demo app.
//
// Without this, a broken exporter and an idle app look identical from the
// outside: no spans arrive in either case. Server-side telemetry keeps
// flowing, dashboards stay green, and the client has quietly gone dark.
//
// This wraps the real exporter and counts what actually leaves the device,
// so the screen can tell the two apart.

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';
import 'package:flutter/foundation.dart';

/// Running totals for spans that left the device, and spans that did not.
class ExportHealth {
  ExportHealth._();

  /// The single instance the exporter writes to and the UI listens to.
  static final ExportHealth instance = ExportHealth._();

  /// Spans successfully handed to the Collector.
  final ValueNotifier<int> exported = ValueNotifier<int>(0);

  /// Spans dropped because the export failed, after the SDK's own retries.
  final ValueNotifier<int> failed = ValueNotifier<int>(0);

  /// The most recent export error, for the on-screen detail line.
  final ValueNotifier<String?> lastError = ValueNotifier<String?>(null);

  /// Forgets previous failures. Used by the UI's retry affordance.
  void clearError() => lastError.value = null;
}

/// Delegates to [inner] and records whether each batch made it.
///
/// Deliberately rethrows: the batch processor already handles export errors,
/// and swallowing them here would change the SDK's retry and drop behaviour.
class CountingSpanExporter implements SpanExporter {
  /// Wraps [inner], which does the real work.
  CountingSpanExporter(this.inner);

  /// The exporter this one delegates to.
  final SpanExporter inner;

  @override
  Future<void> export(List<Span> spans) async {
    try {
      await inner.export(spans);
      ExportHealth.instance.exported.value += spans.length;
    } catch (e) {
      ExportHealth.instance.failed.value += spans.length;
      ExportHealth.instance.lastError.value = e.toString();
      rethrow;
    }
  }

  @override
  Future<void> forceFlush() => inner.forceFlush();

  @override
  Future<void> shutdown() => inner.shutdown();
}
