import 'dart:async';
import 'dart:convert';

import 'package:baocode/kernel/pi/pi_transport.dart';
import 'package:flutter_test/flutter_test.dart';

class _FakeChild implements PiChild {
  final StreamController<List<int>> _out =
      StreamController<List<int>>.broadcast(sync: true);
  final StreamController<List<int>> _err =
      StreamController<List<int>>.broadcast(sync: true);
  final Completer<int> _exit = Completer<int>();
  final List<List<int>> written = [];
  bool stdinClosed = false;

  @override
  Stream<List<int>> get stdout => _out.stream;

  @override
  Stream<List<int>> get stderr => _err.stream;

  @override
  Future<int> get exitCode => _exit.future;

  void push(List<int> bytes) => _out.add(bytes);

  void pushRecord(Object record) =>
      push(utf8.encode('${jsonEncode(record)}\n'));

  Future<void> finish(int code) async {
    await _out.close();
    await _err.close();
    _exit.complete(code);
  }

  @override
  void write(List<int> bytes) => written.add(bytes);

  @override
  Future<void> closeStdin() async => stdinClosed = true;

  bool killed = false;

  @override
  void kill({bool force = false}) => killed = true;
}

void main() {
  late _FakeChild child;
  late PiProcessTransport transport;
  late List<Map<String, Object?>> records;
  late StreamSubscription<Map<String, Object?>> subscription;

  setUp(() {
    child = _FakeChild();
    transport = PiProcessTransport(child);
    records = [];
    subscription = transport.records.listen(records.add);
  });

  tearDown(() async {
    await subscription.cancel();
  });

  test('keeps a multi-byte character whole across chunks', () async {
    final line = utf8.encode('{"type":"message_update","delta":"你好"}\n');
    for (final byte in line) {
      child.push([byte]);
    }
    await pumpEventQueue();
    expect(records, [
      {'type': 'message_update', 'delta': '你好'},
    ]);
  });

  test('does not split a record on U+2028 or U+2029', () async {
    child.pushRecord({'type': 'message_update', 'delta': 'a b c'});
    await pumpEventQueue();
    expect(records, [
      {'type': 'message_update', 'delta': 'a b c'},
    ]);
  });

  test('accepts CRLF line endings', () async {
    child.push(utf8.encode('{"type":"agent_settled","aborted":false}\r\n'));
    await pumpEventQueue();
    expect(records, [
      {'type': 'agent_settled', 'aborted': false},
    ]);
  });

  test('keeps non-protocol lines out of records', () async {
    child.push(utf8.encode('a diagnostic line\n'));
    child.pushRecord({'type': 'agent_start'});
    await pumpEventQueue();
    expect(records, [
      {'type': 'agent_start'},
    ]);
  });

  test('writes one JSON record a line', () {
    transport.write({'id': '1', 'type': 'get_state'});
    expect(child.written, hasLength(1));
    expect(
      utf8.decode(child.written.single),
      '{"id":"1","type":"get_state"}\n',
    );
  });

  test('completes exited only after stdout closes', () async {
    var done = false;
    unawaited(transport.exited.then((_) => done = true));

    child.push(utf8.encode('stderr-ish\n'));
    await pumpEventQueue();
    expect(done, isFalse);

    await child.finish(3);
    await pumpEventQueue();
    expect(done, isTrue);
    expect((await transport.exited).code, 3);
    expect((await transport.exited).stderr, contains('stderr-ish'));
  });

  test('close asks the process to go and kills it when it does not', () async {
    transport.close();
    expect(child.stdinClosed, isTrue);
    expect(child.killed, isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(child.killed, isTrue);
  });
}
