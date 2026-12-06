import 'package:baocode/chat/chat_models.dart'
    show
        CommandStatus,
        OriginalByEdits,
        TerminalItem,
        ThinkingItem,
        ToolCallItem;
import 'package:baocode/kernel/agent_kernel.dart';
import 'package:baocode/kernel/kernel_event.dart';
import 'package:baocode/kernel/kernel_types.dart';
import 'package:baocode/kernel/pi/mock_pi_transport.dart';
import 'package:baocode/kernel/pi/pi_kernel.dart';
import 'package:baocode/kernel/pi/pi_transport.dart';
import 'package:flutter/material.dart' show Icons;
import 'package:flutter_test/flutter_test.dart';

KernelDescriptor _descriptor() => KernelDescriptor(
  id: 'pi',
  label: 'Pi',
  icon: Icons.terminal_rounded,
  description: 'Pi coding agent',
  create: (_) => throw UnimplementedError(),
);

(PiKernel, MockPiTransport, List<KernelEvent>) _make() {
  final transport = MockPiTransport();
  final kernel = PiKernel(
    _descriptor(),
    const KernelContext(),
    start: (_) async => transport,
  );
  final events = <KernelEvent>[];
  kernel.events.listen(events.add);
  return (kernel, transport, events);
}

void main() {
  test(
    'streams an assistant text and ends the turn on agent_settled',
    () async {
      final (kernel, transport, events) = _make();
      kernel.send(const KernelTurn(id: 't1', text: 'hi'));
      await pumpEventQueue();

      final sent = transport.written.map((record) => record['type']).toList();
      expect(sent, containsAllInOrder(['get_state', 'prompt']));
      expect(kernel.sessionId, 'pi-mock');
      expect(kernel.health.status, KernelHealthStatus.ready);

      transport.finishTurn(text: 'Hello.');
      await pumpEventQueue();

      final deltas = events.whereType<TextDelta>().toList();
      expect(deltas.map((event) => event.text), ['Hello.']);
      expect(deltas.single.offset, 0);

      final started = events.whereType<TurnStarted>().single;
      expect(started.turnId, 't1');

      final ended = events.whereType<TurnEnded>().single;
      expect(ended.turnId, 't1');
      expect(ended.interrupted, isFalse);
    },
  );

  test('agent_end alone does not end the turn', () async {
    final (kernel, transport, events) = _make();
    kernel.send(const KernelTurn(id: 't2', text: 'hi'));
    await pumpEventQueue();

    transport.push({
      'type': 'agent_end',
      'messages': const [],
      'willRetry': false,
    });
    await pumpEventQueue();
    expect(events.whereType<TurnEnded>(), isEmpty);

    transport.push({'type': 'agent_settled', 'aborted': false});
    await pumpEventQueue();
    expect(events.whereType<TurnEnded>(), hasLength(1));
  });

  test('streams a thought as a thinking item', () async {
    final (kernel, transport, events) = _make();
    kernel.send(const KernelTurn(id: 't3', text: 'hi'));
    await pumpEventQueue();

    transport.push({
      'type': 'message_start',
      'message': {'role': 'assistant', 'content': const []},
    });
    transport.push({
      'type': 'message_update',
      'assistantMessageEvent': {'type': 'thinking_start', 'contentIndex': 0},
    });
    transport.push({
      'type': 'message_update',
      'assistantMessageEvent': {
        'type': 'thinking_delta',
        'contentIndex': 0,
        'delta': 'Thinking',
      },
    });
    transport.push({
      'type': 'message_update',
      'assistantMessageEvent': {
        'type': 'thinking_end',
        'contentIndex': 0,
        'content': 'Thinking',
      },
    });
    await pumpEventQueue();

    final upserted = events.whereType<ItemUpserted>().toList();
    expect(upserted.any((event) => event.item is ThinkingItem), isTrue);
    expect(events.whereType<TextDelta>().single.text, 'Thinking');
    expect(events.whereType<ItemCompleted>(), hasLength(1));
  });

  test('cancel aborts and ends the turn as interrupted', () async {
    final (kernel, transport, events) = _make();
    kernel.send(const KernelTurn(id: 't4', text: 'hi'));
    await pumpEventQueue();

    kernel.cancel();
    await pumpEventQueue();

    expect(
      transport.written.map((record) => record['type']),
      contains('abort'),
    );
    expect(events.whereType<TurnEnded>().single.interrupted, isTrue);
  });

  test('a failed start leaves health failed', () async {
    final kernel = PiKernel(
      _descriptor(),
      const KernelContext(),
      start: (_) async => throw const PiUnavailable('Pi was not found.'),
    );
    kernel.prepare();
    await pumpEventQueue();

    expect(kernel.health.status, KernelHealthStatus.failed);
    expect(kernel.health.message, 'Pi could not start.');
    expect(kernel.health.detail, contains('Pi was not found.'));
  });

  test('dispose closes its event stream', () async {
    final (kernel, transport, _) = _make();
    kernel.prepare();
    await pumpEventQueue();
    var done = false;
    kernel.events.listen(null, onDone: () => done = true);
    kernel.dispose();
    await pumpEventQueue();
    await transport.exited;
    expect(done, isTrue);
  });

  test('maps a bash tool to a terminal row', () async {
    final (kernel, transport, events) = _make();
    kernel.send(const KernelTurn(id: 't5', text: 'hi'));
    await pumpEventQueue();

    transport.push({
      'type': 'tool_execution_start',
      'toolCallId': 'c1',
      'toolName': 'bash',
      'args': {'command': 'ls'},
    });
    await pumpEventQueue();
    expect(
      (events.whereType<ItemUpserted>().last.item as TerminalItem).status,
      CommandStatus.running,
    );

    transport.push({
      'type': 'tool_execution_end',
      'toolCallId': 'c1',
      'toolName': 'bash',
      'result': {
        'content': [
          {'type': 'text', 'text': 'a.txt'},
        ],
      },
      'isError': false,
    });
    await pumpEventQueue();
    final done = events.whereType<ItemUpserted>().last.item as TerminalItem;
    expect(done.output, 'a.txt');
    expect(done.status, CommandStatus.succeeded);
  });

  test('maps a read tool to a tool row', () async {
    final (kernel, transport, events) = _make();
    kernel.send(const KernelTurn(id: 't6', text: 'hi'));
    await pumpEventQueue();

    transport.push({
      'type': 'tool_execution_start',
      'toolCallId': 'c2',
      'toolName': 'read',
      'args': {'path': 'lib/a.dart'},
    });
    await pumpEventQueue();
    final item = events.whereType<ItemUpserted>().last.item as ToolCallItem;
    expect(item.target, 'a.dart');
    expect(item.path, 'lib/a.dart');
  });

  test('reports an edit as a pending file change', () async {
    final (kernel, transport, events) = _make();
    kernel.send(const KernelTurn(id: 't7', text: 'hi'));
    await pumpEventQueue();

    transport.push({
      'type': 'tool_execution_start',
      'toolCallId': 'c3',
      'toolName': 'edit',
      'args': {
        'path': 'lib/a.dart',
        'edits': [
          {'oldText': 'a', 'newText': 'b'},
        ],
      },
    });
    transport.push({
      'type': 'tool_execution_end',
      'toolCallId': 'c3',
      'toolName': 'edit',
      'result': const {},
      'isError': false,
    });
    await pumpEventQueue();

    final edited = events.whereType<FileEdited>().single;
    expect(edited.change.path, 'lib/a.dart');
    expect(edited.original, isA<OriginalByEdits>());
  });

  test('answers a confirm dialog as approval', () async {
    final (kernel, transport, events) = _make();
    kernel.send(const KernelTurn(id: 't8', text: 'hi'));
    await pumpEventQueue();

    transport.push({
      'type': 'extension_ui_request',
      'id': 'ui1',
      'method': 'confirm',
      'title': 'Allow bash?',
      'message': 'ls',
    });
    await pumpEventQueue();
    final request =
        events.whereType<InteractionRequested>().single.request
            as ApprovalRequest;

    kernel.answer(request.id, const ApprovalAnswer(ApprovalDecision.allowOnce));
    await pumpEventQueue();

    expect(events.whereType<InteractionResolved>(), isNotEmpty);
    expect(transport.written.last, {
      'type': 'extension_ui_response',
      'id': 'ui1',
      'confirmed': true,
    });
  });

  test('answers a select dialog with the picked option', () async {
    final (kernel, transport, events) = _make();
    kernel.send(const KernelTurn(id: 't9', text: 'hi'));
    await pumpEventQueue();

    transport.push({
      'type': 'extension_ui_request',
      'id': 'ui2',
      'method': 'select',
      'title': 'Pick one',
      'options': ['A', 'B'],
    });
    await pumpEventQueue();
    final request =
        events.whereType<InteractionRequested>().single.request
            as QuestionRequest;

    kernel.answer(
      request.id,
      const QuestionAnswer([
        ['B'],
      ]),
    );
    await pumpEventQueue();

    expect(transport.written.last['value'], 'B');
  });

  test('offers the models Pi reports and switches model', () async {
    final (kernel, transport, _) = _make();
    kernel.send(const KernelTurn(id: 't10', text: 'hi'));
    await pumpEventQueue();

    expect(kernel.model.options.map((option) => option.id), [
      'mock/mock-model',
      'mock/other-model',
    ]);
    expect(kernel.contextWindow, 100000);

    kernel.model.select('mock/other-model');
    await pumpEventQueue();
    expect(
      transport.written.where((record) => record['type'] == 'set_model').last,
      containsPair('modelId', 'other-model'),
    );
  });

  test('offers the thinking levels Pi reports and sets one', () async {
    final (kernel, transport, _) = _make();
    kernel.send(const KernelTurn(id: 't11', text: 'hi'));
    await pumpEventQueue();

    expect(
      kernel.effort.optionsFor('mock/mock-model').map((option) => option.id),
      ['off', 'low', 'medium', 'high'],
    );

    kernel.effort.select('mock/mock-model', 'high');
    await pumpEventQueue();
    expect(
      transport.written.where(
        (record) =>
            record['type'] == 'set_thinking_level' && record['level'] == 'high',
      ),
      isNotEmpty,
    );
  });

  test('holds a prompt while Pi compacts, then sends it', () async {
    final (kernel, transport, _) = _make();
    kernel.prepare();
    await pumpEventQueue();
    transport.push({'type': 'compaction_start', 'reason': 'threshold'});
    await pumpEventQueue();

    kernel.send(const KernelTurn(id: 't12', text: 'hi'));
    await pumpEventQueue();
    expect(
      transport.written.where((record) => record['type'] == 'prompt'),
      isEmpty,
    );

    transport.push({
      'type': 'compaction_end',
      'reason': 'threshold',
      'aborted': false,
    });
    await pumpEventQueue();
    expect(
      transport.written.where((record) => record['type'] == 'prompt'),
      hasLength(1),
    );
  });

  test('reports context usage from message updates', () async {
    final (kernel, transport, events) = _make();
    kernel.send(const KernelTurn(id: 't13', text: 'hi'));
    await pumpEventQueue();

    transport.push({
      'type': 'message_start',
      'message': {'role': 'assistant', 'content': const []},
    });
    transport.push({
      'type': 'message_update',
      'usage': {'totalTokens': 1234},
      'assistantMessageEvent': {
        'type': 'text_delta',
        'contentIndex': 0,
        'delta': 'x',
      },
    });
    await pumpEventQueue();

    final usage = events.whereType<UsageReported>().last.usage;
    expect(usage.used, 1234);
    expect(usage.window, 100000);
  });
}
