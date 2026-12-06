import 'dart:convert';
import 'dart:io';

import 'package:baocode/chat/chat_models.dart'
    show AssistantTextItem, UserMessageItem;
import 'package:baocode/kernel/pi/pi_catalog_io.dart';
import 'package:flutter_test/flutter_test.dart';

String _line(Map<String, Object?> entry) => jsonEncode(entry);

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('pi-catalog-');
  });

  tearDown(() {
    root.deleteSync(recursive: true);
  });

  File writeSession(
    String folder,
    String file,
    List<Map<String, Object?>> entries,
  ) {
    final dir = Directory('${root.path}${Platform.pathSeparator}$folder')
      ..createSync(recursive: true);
    return File('${dir.path}${Platform.pathSeparator}$file')
      ..writeAsStringSync(entries.map(_line).join('\n'));
  }

  test('lists a project\'s sessions with their name and time', () async {
    final file = writeSession(
      '--C--proj--',
      '2026-01-01T00-00-00-000Z_s1.jsonl',
      [
        {
          'type': 'session',
          'version': 3,
          'id': 's1',
          'timestamp': '2026-01-01T00:00:00.000Z',
          'cwd': r'C:\proj',
        },
        {
          'type': 'message',
          'id': 'm1',
          'parentId': null,
          'message': {'role': 'user', 'content': 'First prompt'},
        },
        {
          'type': 'session_info',
          'id': 'i1',
          'parentId': 'm1',
          'name': 'My session',
        },
      ],
    );

    final sessions = await PiCatalog(sessionsDir: root.path)
        .sessionsIn(r'C:\proj');

    expect(sessions, hasLength(1));
    expect(sessions.single.id, 's1');
    expect(sessions.single.title, 'My session');
    expect(sessions.single.cwd, r'C:\proj');
    expect(sessions.single.path, file.path);
  });

  test('falls back to the first prompt when it has no name', () async {
    writeSession('--C--proj--', '2026-01-01T00-00-00-000Z_s2.jsonl', [
      {
        'type': 'session',
        'version': 3,
        'id': 's2',
        'timestamp': '2026-01-01T00:00:00.000Z',
        'cwd': r'C:\proj',
      },
      {
        'type': 'message',
        'id': 'm1',
        'parentId': null,
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': 'Fix the tests'},
          ],
        },
      },
    ]);

    final sessions = await PiCatalog(sessionsDir: root.path)
        .sessionsIn(r'C:\proj');
    expect(sessions.single.title, 'Fix the tests');
  });

  test('groups sessions by the project they ran in', () async {
    for (final (folder, id, cwd) in [
      ('--C--a--', 'sa', r'C:\a'),
      ('--C--b--', 'sb', r'C:\b'),
    ]) {
      writeSession(folder, '2026-01-01T00-00-00-000Z_$id.jsonl', [
        {
          'type': 'session',
          'version': 3,
          'id': id,
          'timestamp': '2026-01-01T00:00:00.000Z',
          'cwd': cwd,
        },
      ]);
    }

    final projects = await PiCatalog(sessionsDir: root.path).projects();
    expect(
      projects.map((project) => project.path),
      containsAll([r'C:\a', r'C:\b']),
    );
    expect(projects.every((project) => project.sessions.length == 1), isTrue);
  });

  test('a folder with no sessions lists nothing', () async {
    final sessions = await PiCatalog(sessionsDir: root.path)
        .sessionsIn(r'C:\nowhere');
    expect(sessions, isEmpty);
  });

  test('reads the active branch as history, oldest first', () async {
    final file = writeSession(
      '--C--proj--',
      '2026-01-01T00-00-00-000Z_s4.jsonl',
      [
        {
          'type': 'session',
          'version': 3,
          'id': 's4',
          'timestamp': '2026-01-01T00:00:00.000Z',
          'cwd': r'C:\proj',
        },
        {
          'type': 'message',
          'id': 'm1',
          'parentId': null,
          'message': {'role': 'user', 'content': 'Hello', 'timestamp': 1000},
        },
        {
          'type': 'message',
          'id': 'm2',
          'parentId': 'm1',
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'Hi there'},
            ],
            'timestamp': 2000,
          },
        },
      ],
    );

    final history = await readPiHistory(file.path);
    expect(history.map((item) => item.$1), ['m1', 'm2']);
    expect((history.first.$2 as UserMessageItem).text, 'Hello');
    expect((history.last.$2 as AssistantTextItem).raw, 'Hi there');
  });

  test('deletes a session by its id', () async {
    final file = writeSession(
      '--C--proj--',
      '2026-01-01T00-00-00-000Z_s3.jsonl',
      [
        {
          'type': 'session',
          'version': 3,
          'id': 's3',
          'timestamp': '2026-01-01T00:00:00.000Z',
          'cwd': r'C:\proj',
        },
      ],
    );

    await PiCatalog(sessionsDir: root.path).delete('s3');
    expect(file.existsSync(), isFalse);
  });
}
