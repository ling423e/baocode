import 'dart:convert';
import 'dart:io';

import '../../chat/chat_models.dart';
import '../agent_kernel.dart';

/// Pi's sessions under `~/.pi/agent/sessions` (or
/// `PI_CODING_AGENT_SESSION_DIR`, or `--session-dir`):
/// `--<cwd, its separators as dashes>--/<time>_<id>.jsonl`.
SessionCatalog createPiCatalog() => PiCatalog();

/// The active branch of a kept session, oldest first: the last entry's
/// `parentId` chain back to its root, its messages as user and assistant
/// texts.
Future<List<(String, ChatItem)>> readPiHistory(String path) async {
  try {
    final entries = <Map<String, Object?>>[];
    for (final line in await File(path).readAsLines()) {
      if (line.trim().isEmpty) continue;
      try {
        final decoded = jsonDecode(line);
        if (decoded is Map) entries.add(decoded.cast<String, Object?>());
      } on FormatException {
        continue;
      }
    }
    if (entries.isEmpty) return const [];

    final byId = <String, Map<String, Object?>>{
      for (final entry in entries)
        if (entry['id'] case final String id) id: entry,
    };
    final chain = <Map<String, Object?>>[];
    final seen = <String>{};
    Object? cursor = entries.last['id'];
    while (cursor is String && seen.add(cursor)) {
      final entry = byId[cursor];
      if (entry == null) break;
      chain.add(entry);
      cursor = entry['parentId'];
    }

    final items = <(String, ChatItem)>[];
    for (final entry in chain.reversed) {
      if (entry['type'] != 'message') continue;
      final id = entry['id'];
      final message = entry['message'];
      if (id is! String || message is! Map) continue;
      final text = _textOfContent(message['content']);
      if (text == null || text.isEmpty) continue;
      final at = message['timestamp'] is int
          ? DateTime.fromMillisecondsSinceEpoch(message['timestamp'] as int)
          : null;
      switch (message['role']) {
        case 'user':
          items.add((id, UserMessageItem(text: text, sentAt: at)));
        case 'assistant':
          items.add((id, AssistantTextItem(text, at: at)));
      }
    }
    return items;
  } on Object {
    return const [];
  }
}

class PiCatalog implements SessionCatalog {
  PiCatalog({String? sessionsDir}) : _dir = sessionsDir ?? _defaultDir();

  final String _dir;

  static String _defaultDir() {
    final env = Platform.environment['PI_CODING_AGENT_SESSION_DIR'];
    if (env != null && env.isNotEmpty) return env;
    final home =
        Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '';
    return '$home/.pi/agent/sessions';
  }

  @override
  Future<List<ProjectRecord>> projects() async {
    final root = Directory(_dir);
    if (!root.existsSync()) return const [];
    final byCwd = <String, List<SessionRecord>>{};
    await for (final entity in root.list()) {
      if (entity is! Directory) continue;
      final name = _name(entity.path);
      if (!name.startsWith('--') || !name.endsWith('--')) continue;
      for (final record in await _sessionsIn(entity)) {
        (byCwd[record.cwd] ??= []).add(record);
      }
    }
    final projects = [
      for (final entry in byCwd.entries)
        ProjectRecord(
          path: entry.key,
          sessions: entry.value
            ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt)),
        ),
    ];
    projects.sort(
      (a, b) =>
          (b.updatedAt ?? DateTime(0)).compareTo(a.updatedAt ?? DateTime(0)),
    );
    return projects;
  }

  @override
  Future<List<SessionRecord>> sessionsIn(String cwd) async {
    final dir = Directory('$_dir${Platform.pathSeparator}--${_encode(cwd)}--');
    if (!dir.existsSync()) return const [];
    final records = await _sessionsIn(dir);
    records.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return records;
  }

  @override
  Future<void> delete(String id) async {
    final root = Directory(_dir);
    if (!root.existsSync()) return;
    await for (final entity in root.list(recursive: true)) {
      if (entity is File && entity.path.endsWith('_$id.jsonl')) {
        await entity.delete();
      }
    }
  }

  Future<List<SessionRecord>> _sessionsIn(Directory dir) async {
    final records = <SessionRecord>[];
    await for (final entity in dir.list()) {
      if (entity is! File || !entity.path.endsWith('.jsonl')) continue;
      final record = await _read(entity);
      if (record != null) records.add(record);
    }
    return records;
  }

  Future<SessionRecord?> _read(File file) async {
    try {
      final lines = await file.readAsLines();
      if (lines.isEmpty) return null;
      final header = jsonDecode(lines.first);
      if (header is! Map || header['type'] != 'session') return null;
      final id = header['id'];
      final cwd = header['cwd'];
      if (id is! String || cwd is! String) return null;

      String? name;
      String? firstPrompt;
      for (final line in lines.skip(1)) {
        if (line.trim().isEmpty) continue;
        final Object? entry;
        try {
          entry = jsonDecode(line);
        } on FormatException {
          continue;
        }
        if (entry is! Map) continue;
        if (entry['type'] == 'session_info' && entry['name'] is String) {
          name = entry['name'] as String;
          continue;
        }
        if (firstPrompt == null && entry['type'] == 'message') {
          final message = entry['message'];
          if (message is Map && message['role'] == 'user') {
            firstPrompt = _textOfContent(message['content']);
          }
        }
      }
      final title = name == null || name.isEmpty ? firstPrompt ?? '' : name;
      return SessionRecord(
        id: id,
        title: _shorten(title),
        updatedAt: file.statSync().modified,
        cwd: cwd,
        path: file.path,
      );
    } on Object {
      return null;
    }
  }

  static String _name(String path) {
    final at = path.lastIndexOf(RegExp(r'[/\\]'));
    return at < 0 ? path : path.substring(at + 1);
  }

  /// As Pi names a folder: its leading separator gone, each `/`, `\\` and
  /// `:` a dash.
  static String _encode(String cwd) {
    final trimmed = cwd.replaceFirst(RegExp(r'^[/\\]+'), '');
    return trimmed.replaceAll(RegExp(r'[/\\:]'), '-');
  }

  static String _shorten(String text) {
    final line = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    return line.length <= 80 ? line : '${line.substring(0, 79)}…';
  }
}

String? _textOfContent(Object? content) {
  if (content is String) return content;
  if (content is List) {
    final parts = <String>[];
    for (final raw in content) {
      if (raw is Map && raw['type'] == 'text' && raw['text'] is String) {
        parts.add(raw['text'] as String);
      } else if (raw is String) {
        parts.add(raw);
      }
    }
    if (parts.isNotEmpty) return parts.join('\n');
  }
  return null;
}
