@Tags(['pi-e2e'])
library;

import 'dart:async';
import 'dart:io';

import 'package:baocode/chat/chat_models.dart' show AssistantTextItem;
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/pi/pi_kernel.dart';
import 'package:baocode/kernel/pi/pi_transport.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

/// A real Pi, a real model: opt in with
/// `flutter test --run-skipped -t pi-e2e test/e2e_pi_real_test.dart`.
/// Spends a fraction of a cent.
void main() {
  test('runs a real turn and reports its answer', () async {
    final folder = Directory.systemTemp.createTempSync('pi-e2e-');
    addTearDown(() {
      try {
        folder.deleteSync(recursive: true);
      } on Object {
        // Windows may still hold a file open.
      }
    });

    final kernel = PiKernel(
      KernelDescriptor(
        id: 'pi',
        label: 'Pi',
        icon: Icons.terminal_rounded,
        description: 'Pi',
        create: (_) => throw UnimplementedError(),
      ),
      KernelContext(cwd: folder.path),
      start: startPi,
    );
    addTearDown(kernel.dispose);

    final events = <KernelEvent>[];
    final ended = Completer<void>();
    kernel.events.listen((event) {
      events.add(event);
      if (event is TurnEnded && !ended.isCompleted) ended.complete();
    });

    kernel.send(const KernelTurn(id: 'e2e-1', text: 'Reply with exactly: OK'));
    await ended.future.timeout(const Duration(minutes: 2));

    final texts = events
        .whereType<ItemCompleted>()
        .map((event) => event.item)
        .whereType<AssistantTextItem>()
        .map((item) => item.raw)
        .join('\n');
    expect(texts.toLowerCase(), contains('ok'));
  }, timeout: const Timeout(Duration(minutes: 3)));
}
