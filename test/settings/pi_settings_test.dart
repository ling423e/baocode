import 'package:baocode/kernel/pi/pi_probe.dart';
import 'package:baocode/settings/pages/pi_settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _pump(
  WidgetTester tester,
  Future<PiProbeResult> Function() probe,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: PiSettingsGroup(probe: probe)),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('shows an installed Pi with its version and models', (
    tester,
  ) async {
    await _pump(
      tester,
      () async => const PiProbeResult(
        cli: 'C:/npm/pi.cmd',
        version: '1.8.0',
        models: ['A', 'B'],
      ),
    );

    expect(find.textContaining('Pi 1.8.0'), findsOneWidget);
    expect(find.textContaining('2 models'), findsOneWidget);
  });

  testWidgets('says when Pi is not installed', (tester) async {
    await _pump(
      tester,
      () async => const PiProbeResult(error: 'Pi was not found.'),
    );

    expect(find.textContaining('Pi was not found'), findsWidgets);
  });

  testWidgets('checks again on asking', (tester) async {
    var calls = 0;
    await _pump(tester, () async {
      calls++;
      return PiProbeResult(cli: 'pi', version: calls == 1 ? '1.0.0' : '1.1.0');
    });

    expect(find.textContaining('Pi 1.0.0'), findsOneWidget);
    await tester.tap(find.text('Check again'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Pi 1.1.0'), findsOneWidget);
  });
}
