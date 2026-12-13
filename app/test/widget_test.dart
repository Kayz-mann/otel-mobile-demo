// Copyright (c) 2026 Kayode Balogun.

import 'package:dartastic_opentelemetry/dartastic_opentelemetry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:otel_mobile_demo/main.dart';

void main() {
  setUpAll(() async {
    // The login screen records a screen-view span on mount, so the SDK has
    // to exist. No exporter is configured, so nothing leaves the test.
    await OTel.initialize(serviceName: 'acme-mobile-app-test');
  });

  testWidgets('login screen renders and exposes the sign-in action',
      (WidgetTester tester) async {
    await tester.pumpWidget(const DemoApp());

    expect(find.text('acme'), findsOneWidget);
    expect(find.text('Sign in'), findsOneWidget);
    expect(find.text('Never recorded on a span'), findsOneWidget);
  });
}
