import 'dart:async';

import 'pi_transport.dart';

/// Plays Pi's RPC records: answers commands as the app server does, and
/// takes events pushed into it. Not the server: shapes follow its protocol.
class MockPiTransport implements PiTransport {
  final StreamController<Map<String, Object?>> _records =
      StreamController<Map<String, Object?>>.broadcast(sync: true);
  final Completer<PiExit> _exit = Completer<PiExit>();
  final List<Map<String, Object?>> written = [];

  @override
  Stream<Map<String, Object?>> get records => _records.stream;

  @override
  Future<PiExit> get exited => _exit.future;

  @override
  void write(Map<String, Object?> record) {
    written.add(record);
    final id = record['id'];
    switch (record['type']) {
      case 'get_state':
        respond(id, 'get_state', {
          'sessionId': 'pi-mock',
          'model': {
            'id': 'mock-model',
            'provider': 'mock',
            'name': 'Mock model',
          },
          'thinkingLevel': 'medium',
          'isStreaming': false,
        });
      case 'prompt':
        respond(id, 'prompt', {'disposition': 'started'});
      case 'abort':
        respond(id, 'abort', const {});
      case 'get_available_models':
        respond(id, 'get_available_models', {
          'models': [
            {
              'id': 'mock-model',
              'name': 'Mock model',
              'provider': 'mock',
              'contextWindow': 100000,
            },
            {
              'id': 'other-model',
              'name': 'Other model',
              'provider': 'mock',
              'contextWindow': 200000,
            },
          ],
        });
      case 'get_commands':
        respond(id, 'get_commands', {
          'commands': [
            {'name': 'review', 'description': 'Review the changes'},
          ],
        });
      case 'get_available_thinking_levels':
        respond(id, 'get_available_thinking_levels', {
          'levels': ['off', 'low', 'medium', 'high'],
        });
      case 'get_session_stats':
        respond(id, 'get_session_stats', {
          'contextUsage': {'contextWindow': 100000, 'tokens': 0},
        });
      case 'set_model':
      case 'set_thinking_level':
      case 'set_session_name':
      case 'clear_queue':
        respond(id, record['type'] as String, const {});
    }
  }

  void push(Map<String, Object?> record) {
    if (!_records.isClosed) _records.add(record);
  }

  void respond(Object? id, String command, Map<String, Object?> data) => push({
    'type': 'response',
    'id': id,
    'command': command,
    'success': true,
    'data': data,
  });

  void fail(Object? id, String command, String error) => push({
    'type': 'response',
    'id': id,
    'command': command,
    'success': false,
    'error': error,
  });

  /// One assistant message that streams [text] and ends its turn.
  void finishTurn({String text = 'Done.', bool aborted = false}) {
    push({'type': 'agent_start'});
    push({'type': 'turn_start'});
    push({
      'type': 'message_start',
      'message': {'role': 'assistant', 'content': const []},
    });
    push({
      'type': 'message_update',
      'assistantMessageEvent': {'type': 'text_start', 'contentIndex': 0},
    });
    push({
      'type': 'message_update',
      'assistantMessageEvent': {
        'type': 'text_delta',
        'contentIndex': 0,
        'delta': text,
      },
    });
    push({
      'type': 'message_update',
      'assistantMessageEvent': {
        'type': 'text_end',
        'contentIndex': 0,
        'content': text,
      },
    });
    push({
      'type': 'message_end',
      'message': {
        'role': 'assistant',
        'content': [text],
      },
    });
    push({'type': 'agent_settled', 'aborted': aborted});
  }

  @override
  void close() {
    if (!_exit.isCompleted) _exit.complete(const PiExit(0, ''));
    unawaited(_records.close());
  }
}
