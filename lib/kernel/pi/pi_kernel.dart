import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart' show Icons;

import '../../chat/chat_models.dart';
import '../agent_kernel.dart';
import '../kernel_event.dart';
import '../kernel_types.dart';
import 'pi_catalog.dart';
import 'pi_transport.dart';

/// Starts a Pi process for this kernel (a test replaces it with a fake).
typedef PiStart = Future<PiTransport> Function(PiLaunch launch);

/// Adapts `pi --mode rpc` to [AgentKernel]: JSONL records in, kernel events
/// out.
class PiKernel
    with KernelEventSource
    implements
        AgentKernel,
        SelectsModel,
        SelectsEffort,
        ProvidesCommands,
        ReportsContext,
        RenamesSession,
        LoadsHistory {
  PiKernel(this.descriptor, this._context, {required this.start});

  @override
  final KernelDescriptor descriptor;

  final KernelContext _context;

  /// Starts its process (a fake in tests).
  final PiStart start;

  PiTransport? _transport;
  StreamSubscription<Map<String, Object?>>? _subscription;
  KernelHealth _health = KernelHealth.idle;
  String? _sessionId;

  /// Opens the process; completed when it answers `get_state`.
  Completer<void>? _opening;

  int _requests = 0;
  final Map<Object, Completer<Map<String, Object?>>> _pending = {};

  String? _turn;
  DateTime? _turnStarted;
  final Set<String> _sentTurns = {};

  int _messages = 0;
  String? _messageId;
  final Map<int, _Block> _blocks = {};

  /// Tool calls under way, by Pi's call id: their arguments and item id.
  final Map<String, Map<String, Object?>> _toolArgs = {};
  final Map<String, String> _toolIds = {};

  /// Extension dialogs: our request id to Pi's, and their timeouts.
  final Map<String, String> _dialogs = {};
  final Map<String, Timer> _dialogTimers = {};

  /// Set while Pi compacts: prompts wait for it.
  Completer<void>? _compaction;

  bool _loadingHistory = false;

  @override
  bool get loadingHistory => _loadingHistory;

  @override
  bool get hasEarlierHistory => false;

  @override
  bool get loadingEarlier => false;

  @override
  Future<void> loadEarlier() async {}

  @override
  Future<List<({String promptUuid, int occurrences})>> searchEarlier(
    RegExp pattern,
  ) async => const [];

  @override
  Future<void> loadUntil(String promptUuid) async {}

  // Models, thinking, commands and context, as Pi reports them.
  final Map<String, Map<String, Object?>> _models = {};
  @override
  late final KernelChoiceSource model = LocalChoice(
    const [],
    onChanged: _modelPicked,
  );
  String? _modelId;
  int _contextWindow = 0;
  String _thinkingLevel = 'medium';
  final Map<String, String> _effortByModel = {};
  List<String> _effortLevels = const [
    'off',
    'minimal',
    'low',
    'medium',
    'high',
    'xhigh',
    'max',
  ];
  @override
  late final ModelSetting effort = _PiEffort(this);
  final List<KernelCommand> _commands = [];

  @override
  List<KernelCommand> get commands => _commands;

  @override
  int get contextWindow => _contextWindow;

  @override
  KernelHealth get health => _health;

  @override
  String? get sessionId => _sessionId;

  @override
  Future<void> get stopped => _transport?.exited ?? Future.value();

  @override
  void prepare() {
    if (_transport != null || _opening != null) return;
    _opening = Completer<void>();
    _health = const KernelHealth(KernelHealthStatus.starting);
    emitInfoChanged();
    unawaited(_open());
  }

  Future<void> _open() async {
    try {
      final transport = await start(
        PiLaunch(cwd: _context.cwd, sessionPath: _context.resume?.path),
      );
      _transport = transport;
      _subscription = transport.records.listen(_receive);
      unawaited(transport.exited.then(_exited));
      final state = await _request(
        'get_state',
        timeout: const Duration(seconds: 2),
      );
      _sessionId = state['sessionId'] as String?;
      final current = _map(state['model']);
      if (current != null) {
        _modelId = _modelKey(current);
        _contextWindow = current['contextWindow'] as int? ?? 0;
      }
      _thinkingLevel = state['thinkingLevel'] as String? ?? _thinkingLevel;
      await Future.wait([
        _loadModels(),
        _loadCommands(),
        _loadEffortLevels(),
        _refreshStats(),
      ]);
      if (_context.resume?.path case final path?) {
        _loadingHistory = true;
        final history = await readPiHistory(path);
        _loadingHistory = false;
        if (history.isNotEmpty) {
          emit(HistoryPrepended(nextSeq, history));
          emitInfoChanged();
        }
      }
      _health = KernelHealth.ready;
      emitInfoChanged();
      _opening?.complete();
    } on Object catch (error) {
      _health = KernelHealth(
        KernelHealthStatus.failed,
        message: 'Pi could not start.',
        detail: '$error',
      );
      // Wakes senders, which then find no transport and fail the turn.
      _opening?.complete();
      emitInfoChanged();
    } finally {
      _opening = null;
    }
  }

  String _modelKey(Map<String, Object?> entry) =>
      '${entry['provider']}/${entry['id']}';

  void _modelPicked(String id) {
    if (_models[id] case final entry?) unawaited(_applyModel(entry));
  }

  Future<void> _applyModel(Map<String, Object?> entry) async {
    final key = _modelKey(entry);
    try {
      await _request(
        'set_model',
        params: {'provider': entry['provider'], 'modelId': entry['id']},
        timeout: const Duration(seconds: 10),
      );
      _modelId = key;
      _contextWindow = entry['contextWindow'] as int? ?? _contextWindow;
      if (_effortByModel[key] case final level?) {
        await _request(
          'set_thinking_level',
          params: {'level': level},
          timeout: const Duration(seconds: 10),
        );
        _thinkingLevel = level;
      }
      emitInfoChanged();
    } on Object {
      // Keep what Pi still runs: report that model again.
      (model as LocalChoice).reported = _modelId;
      emitInfoChanged();
    }
  }

  void _selectEffort(String modelId, String level) {
    _effortByModel[modelId] = level;
    if (modelId == _modelId) {
      _thinkingLevel = level;
      unawaited(
        _request(
          'set_thinking_level',
          params: {'level': level},
        ).catchError((Object _) => <String, Object?>{}),
      );
      emitInfoChanged();
    }
  }

  Future<void> _loadModels() async {
    try {
      final data = await _request(
        'get_available_models',
        timeout: const Duration(seconds: 10),
      );
      final list = (data['models'] as List?) ?? const [];
      final options = <KernelOption>[];
      _models.clear();
      for (final raw in list) {
        final entry = _map(raw);
        if (entry == null) continue;
        final key = _modelKey(entry);
        _models[key] = entry;
        options.add(
          KernelOption(
            key,
            entry['name'] as String? ?? key,
            Icons.bolt_rounded,
            entry['provider'] as String? ?? '',
          ),
        );
      }
      final choice = model as LocalChoice;
      choice.options = options;
      choice.reported = _modelId ?? options.firstOrNull?.id;
      // get_state's model may leave its context window out; the catalog has it.
      final current = _modelId == null ? null : _models[_modelId];
      if (current != null) {
        _contextWindow = current['contextWindow'] as int? ?? _contextWindow;
      }
      emitInfoChanged();
    } on Object {
      // What get_state said is all there is.
    }
  }

  Future<void> _loadCommands() async {
    try {
      final data = await _request(
        'get_commands',
        timeout: const Duration(seconds: 10),
      );
      final list = (data['commands'] as List?) ?? const [];
      _commands.clear();
      for (final raw in list) {
        final entry = _map(raw);
        final name = entry?['name'] as String?;
        if (name == null || name.isEmpty) continue;
        _commands.add(
          KernelCommand(
            name,
            entry?['description'] as String? ?? '',
            Icons.terminal_outlined,
          ),
        );
      }
      emitInfoChanged();
    } on Object {
      // No commands to offer.
    }
  }

  Future<void> _loadEffortLevels() async {
    try {
      final data = await _request(
        'get_available_thinking_levels',
        timeout: const Duration(seconds: 10),
      );
      final levels = (data['levels'] as List?)?.whereType<String>().toList();
      if (levels != null && levels.isNotEmpty) _effortLevels = levels;
      emitInfoChanged();
    } on Object {
      // The usual levels apply.
    }
  }

  Future<void> _refreshStats() async {
    try {
      final data = await _request(
        'get_session_stats',
        timeout: const Duration(seconds: 2),
      );
      final usage = _map(data['contextUsage']);
      if (usage != null) {
        emit(
          UsageReported(
            nextSeq,
            ContextUsage(
              window: usage['contextWindow'] as int? ?? _contextWindow,
              used: usage['tokens'] as int? ?? 0,
            ),
          ),
        );
      }
    } on Object {
      // What the messages said stands.
    }
  }

  @override
  void rename(String title) {
    unawaited(
      _request(
        'set_session_name',
        params: {'name': title},
      ).catchError((Object _) => <String, Object?>{}),
    );
    emit(SessionRenamed(nextSeq, title));
  }

  void _exited(PiExit exit) {
    _health = KernelHealth(
      KernelHealthStatus.failed,
      message: 'Pi stopped.',
      detail: exit.stderr.trim().isEmpty ? null : exit.stderr,
    );
    for (final pending in _pending.values) {
      if (!pending.isCompleted) {
        pending.completeError(PiUnavailable('Pi stopped.'));
      }
    }
    _pending.clear();
    _endTurn(interrupted: true);
    emitInfoChanged();
  }

  @override
  void send(KernelTurn turn) {
    if (!_sentTurns.add(turn.id)) return;
    _turn = turn.id;
    _turnStarted = DateTime.now();
    emit(TurnStarted(nextSeq, turn.id));
    emit(
      ItemUpserted(
        nextSeq,
        turn.id,
        UserMessageItem(
          text: turn.text,
          images: turn.images,
          sentAt: _turnStarted!,
        ),
      ),
    );
    unawaited(_start(turn));
  }

  Future<void> _start(KernelTurn turn) async {
    prepare();
    try {
      await _opening?.future;
      if (_transport == null) throw const PiUnavailable('Pi is not running.');
      // Pi refuses a prompt while it compacts: wait for that to finish.
      if (_compaction case final compaction?) await compaction.future;
      await _request('prompt', params: {'message': turn.text});
    } on Object catch (error) {
      _health = KernelHealth(
        KernelHealthStatus.failed,
        message: 'Pi could not run this turn.',
        detail: '$error',
      );
      emitInfoChanged();
      _endTurn(interrupted: true);
    }
  }

  @override
  void cancel() {
    final turn = _turn;
    if (turn == null) return;
    unawaited(_request('abort').catchError((Object _) => <String, Object?>{}));
    _endTurn(interrupted: true);
  }

  @override
  void answer(String requestId, InteractionAnswer answer) {
    final piId = _dialogs.remove(requestId);
    if (piId == null) return;
    _dialogTimers.remove(requestId)?.cancel();
    emit(InteractionResolved(nextSeq, requestId));
    final response = <String, Object?>{};
    switch (answer) {
      case ApprovalAnswer(
        decision: ApprovalDecision.allowOnce || ApprovalDecision.allowAlways,
      ):
        response['confirmed'] = true;
      case ApprovalAnswer():
        response['confirmed'] = false;
      case QuestionAnswer(skipped: true):
        response['cancelled'] = true;
      case QuestionAnswer(:final picks):
        final first = picks.isEmpty || picks.first.isEmpty
            ? null
            : picks.first.first;
        if (first == null) {
          response['cancelled'] = true;
        } else {
          response['value'] = first;
        }
    }
    _transport?.write({
      'type': 'extension_ui_response',
      'id': piId,
      ...response,
    });
  }

  @override
  void restart() {
    release();
    prepare();
  }

  @override
  void release() {
    if (_turn != null) return;
    final transport = _transport;
    _transport = null;
    unawaited(_subscription?.cancel());
    _subscription = null;
    transport?.close();
    _health = KernelHealth.idle;
    emitInfoChanged();
  }

  @override
  void dispose() {
    unawaited(_subscription?.cancel());
    _subscription = null;
    _transport?.close();
    _transport = null;
    closeEvents();
  }

  Future<Map<String, Object?>> _request(
    String type, {
    Map<String, Object?> params = const {},
    Duration timeout = const Duration(seconds: 30),
  }) {
    final id = 'baocode-${++_requests}';
    final pending = Completer<Map<String, Object?>>();
    _pending[id] = pending;
    _transport?.write({'id': id, 'type': type, ...params});
    return pending.future.timeout(
      timeout,
      onTimeout: () {
        _pending.remove(id);
        throw PiTimeout(type);
      },
    );
  }

  void _receive(Map<String, Object?> record) {
    final type = record['type'] as String?;
    if (type == null) return;
    if (type == 'response') {
      _respond(record);
      return;
    }
    switch (type) {
      case 'agent_start':
        emit(
          ActivityReported(
            nextSeq,
            KernelActivity(KernelActivityKind.waiting, DateTime.now()),
          ),
        );
      case 'agent_settled':
        emit(ActivityReported(nextSeq, null));
        _endTurn(interrupted: record['aborted'] == true);
      case 'compaction_start':
        _compaction ??= Completer<void>();
        emit(
          ActivityReported(
            nextSeq,
            KernelActivity(KernelActivityKind.compacting, DateTime.now()),
          ),
        );
      case 'compaction_end':
        _compaction?.complete();
        _compaction = null;
        emit(ActivityReported(nextSeq, null));
      case 'message_start':
        _messageStarted(record['message']);
      case 'message_update':
        _messageUpdate(record);
      case 'message_end':
        _messageEnded(record['message']);
      case 'tool_execution_start':
        _toolStart(record);
      case 'tool_execution_update':
        _toolUpdate(record);
      case 'tool_execution_end':
        _toolEnd(record);
      case 'extension_ui_request':
        _extensionUi(record);
      case 'session_info_changed':
        if (record['name'] case final String name when name.isNotEmpty) {
          emit(SessionRenamed(nextSeq, name));
        }
    }
  }

  void _respond(Map<String, Object?> record) {
    final id = record['id'];
    final pending = id == null ? null : _pending.remove(id);
    if (pending == null) return;
    if (record['success'] == false) {
      pending.completeError(
        PiCommandError(
          record['command'] as String? ?? '',
          record['error'] as String? ?? 'unknown error',
        ),
      );
      return;
    }
    pending.complete(_map(record['data']) ?? const {});
  }

  void _messageStarted(Object? raw) {
    final message = _map(raw);
    if (message?['role'] != 'assistant') return;
    _messageId = 'pi:m${++_messages}';
    _blocks.clear();
  }

  void _messageUpdate(Map<String, Object?> record) {
    final messageId = _messageId;
    if (messageId == null) return;
    final update = _map(record['assistantMessageEvent']);
    if (update == null) return;
    final index = update['contentIndex'] as int? ?? 0;
    switch (update['type']) {
      case 'thinking_start':
        _startBlock(messageId, index, _BlockKind.thought);
      case 'thinking_delta':
        _delta(index, update['delta'] as String? ?? '');
      case 'thinking_end':
        _completeBlock(index, authoritative: update['content']);
      case 'text_start':
        _startBlock(messageId, index, _BlockKind.text);
      case 'text_delta':
        _delta(index, update['delta'] as String? ?? '');
      case 'text_end':
        _completeBlock(index, authoritative: update['content']);
    }
    if (record['usage'] case final Map usage) {
      final total = usage['totalTokens'];
      if (total is int && _contextWindow > 0) {
        emit(
          UsageReported(
            nextSeq,
            ContextUsage(window: _contextWindow, used: total),
          ),
        );
      }
    }
  }

  void _messageEnded(Object? raw) {
    if (_map(raw)?['role'] != 'assistant') return;
    for (final index in [..._blocks.keys]) {
      _completeBlock(index);
    }
    _blocks.clear();
    _messageId = null;
  }

  void _toolStart(Map<String, Object?> record) {
    final callId = record['toolCallId'] as String?;
    final name = record['toolName'] as String?;
    if (callId == null || name == null) return;
    final args = _map(record['args']) ?? const <String, Object?>{};
    _toolArgs[callId] = args;
    final id = 'pi:tool:$callId';
    _toolIds[callId] = id;
    emit(
      ItemUpserted(
        nextSeq,
        id,
        _toolItem(callId, name, args, null),
        streaming: true,
      ),
    );
  }

  void _toolUpdate(Map<String, Object?> record) {
    final callId = record['toolCallId'] as String?;
    final id = callId == null ? null : _toolIds[callId];
    if (callId == null || id == null) return;
    final name = record['toolName'] as String? ?? '';
    final args = _toolArgs[callId] ?? const <String, Object?>{};
    emit(
      ItemUpserted(
        nextSeq,
        id,
        _toolItem(
          callId,
          name,
          args,
          record['partialResult'] ?? <String, Object?>{},
        ),
        streaming: true,
      ),
    );
  }

  void _toolEnd(Map<String, Object?> record) {
    final callId = record['toolCallId'] as String?;
    if (callId == null) return;
    final id = _toolIds.remove(callId);
    final name = record['toolName'] as String? ?? '';
    final args = _toolArgs.remove(callId) ?? const <String, Object?>{};
    final result = record['result'];
    if (id == null) return;
    emit(
      ItemUpserted(
        nextSeq,
        id,
        _toolItem(
          callId,
          name,
          args,
          result,
          failed: record['isError'] == true,
        ),
      ),
    );
    _filesFromTool(callId, name, args, result);
  }

  ChatItem _toolItem(
    String callId,
    String name,
    Map<String, Object?> args,
    Object? result, {
    bool failed = false,
  }) {
    final status = result == null
        ? ToolStatus.running
        : failed
        ? ToolStatus.failed
        : ToolStatus.succeeded;
    final output = _resultText(result);
    final path = _string(args['path']);
    final target = path != null
        ? _baseName(path)
        : _string(args['pattern']) ??
              _string(args['query']) ??
              _string(args['command']) ??
              name;
    switch (name) {
      case 'bash':
        return TerminalItem(
          command: _string(args['command']) ?? '',
          output: output,
          status: result == null
              ? CommandStatus.running
              : failed
              ? CommandStatus.failed
              : CommandStatus.succeeded,
        );
      case 'read':
        return ToolCallItem(
          kind: ToolKind.read,
          target: target,
          path: path,
          output: output,
          status: status,
          callId: callId,
        );
      case 'grep':
      case 'find':
      case 'search':
        final results = output
            .split('\n')
            .where((line) => line.trim().isNotEmpty)
            .take(50)
            .toList();
        return ToolCallItem(
          kind: ToolKind.grep,
          target: target,
          detail: result == null ? null : '${results.length} results',
          results: results,
          output: output,
          status: status,
          callId: callId,
        );
      case 'ls':
        return ToolCallItem(
          kind: ToolKind.listDir,
          target: target,
          output: output,
          status: status,
          callId: callId,
        );
      case 'edit':
      case 'write':
        return ToolCallItem(
          kind: ToolKind.edit,
          target: target,
          path: path,
          output: output,
          status: status,
          callId: callId,
        );
      default:
        return ToolCallItem(
          kind: name.startsWith('mcp') ? ToolKind.mcp : ToolKind.other,
          target: name,
          tool: name,
          output: output,
          status: status,
          input: args,
          callId: callId,
        );
    }
  }

  void _filesFromTool(
    String callId,
    String name,
    Map<String, Object?> args,
    Object? result,
  ) {
    if (name != 'edit' && name != 'write') return;
    final path = _string(args['path']);
    if (path == null) return;
    final details = _map(_map(result)?['details']);
    final diff = details?['diff'] ?? details?['patch'];
    if (diff is String && diff.isNotEmpty) {
      _diffItem(callId, path, diff);
      return;
    }
    final edits = args['edits'];
    if (edits is List && edits.isNotEmpty) {
      final pairs = <({String before, String after})>[];
      var added = 0;
      var removed = 0;
      for (final raw in edits) {
        final edit = _map(raw);
        final before = edit?['oldText'] as String? ?? '';
        final after = edit?['newText'] as String? ?? '';
        pairs.add((before: before, after: after));
        added += after.split('\n').length;
        removed += before.split('\n').length;
      }
      emit(
        FileEdited(
          nextSeq,
          FileChange(path: path, added: added, removed: removed),
          original: OriginalByEdits(pairs),
        ),
      );
    }
  }

  void _diffItem(String id, String path, String diff) {
    final lines = <DiffLine>[];
    var added = 0;
    var removed = 0;
    var oldLine = 1;
    var newLine = 1;
    final hunk = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');
    for (final line in diff.split('\n')) {
      if (hunk.firstMatch(line) case final match?) {
        oldLine = int.parse(match.group(1)!);
        newLine = int.parse(match.group(2)!);
        continue;
      }
      if (line.isEmpty) continue;
      final text = line.substring(1);
      switch (line[0]) {
        case '+':
          lines.add(DiffLine(DiffLineType.added, newLine++, text));
          added++;
        case '-':
          lines.add(DiffLine(DiffLineType.removed, oldLine++, text));
          removed++;
        default:
          lines.add(DiffLine(DiffLineType.context, newLine++, text));
          oldLine++;
      }
    }
    final slash = path.lastIndexOf(RegExp(r'[/\\]'));
    emit(
      ItemUpserted(
        nextSeq,
        'pi:diff:$id',
        CodeDiffItem(
          fileName: path.substring(slash + 1),
          directory: slash < 0 ? '' : path.substring(0, slash),
          lines: lines,
        ),
      ),
    );
    emit(
      FileEdited(
        nextSeq,
        FileChange(path: path, added: added, removed: removed),
        original: OriginalByPatch(diff),
      ),
    );
  }

  void _extensionUi(Map<String, Object?> record) {
    final method = record['method'] as String?;
    final piId = record['id'];
    if (method == null || piId == null) return;
    final id = 'pi:ui:$piId';
    final title = record['title'] as String? ?? '';
    switch (method) {
      case 'confirm':
        _dialogs[id] = '$piId';
        final message = record['message'] as String?;
        emit(
          InteractionRequested(
            nextSeq,
            ApprovalRequest(
              id: id,
              title: title.isEmpty ? 'Allow?' : title,
              toolName: 'pi',
              reason: message,
              preview: message == null ? null : TextPreview(message),
            ),
          ),
        );
      case 'select':
        _dialogs[id] = '$piId';
        emit(
          InteractionRequested(
            nextSeq,
            QuestionRequest(
              id: id,
              title: title,
              questions: [
                Question(
                  prompt: title,
                  options: [
                    for (final option in record['options'] as List? ?? const [])
                      if (option is String) QuestionOption(option),
                  ],
                  allowOther: false,
                ),
              ],
            ),
          ),
        );
      case 'input':
      case 'editor':
        _dialogs[id] = '$piId';
        emit(
          InteractionRequested(
            nextSeq,
            QuestionRequest(
              id: id,
              title: title,
              questions: [
                Question(
                  prompt: title,
                  options: const [],
                  allowOther: true,
                  otherLabel: record['placeholder'] as String?,
                ),
              ],
            ),
          ),
        );
      default:
        return;
    }
    final timeout = record['timeout'];
    if (timeout is int && timeout > 0) {
      _dialogTimers[id] = Timer(Duration(milliseconds: timeout), () {
        if (_dialogs.remove(id) != null) {
          emit(InteractionResolved(nextSeq, id));
        }
      });
    }
  }

  static String? _string(Object? value) =>
      value is String && value.isNotEmpty ? value : null;

  static String _baseName(String path) {
    final at = path.lastIndexOf(RegExp(r'[/\\]'));
    return at < 0 ? path : path.substring(at + 1);
  }

  static String _resultText(Object? result) {
    if (result is String) return result;
    final map = _map(result);
    if (map == null) return '';
    final content = map['content'];
    if (content is List) {
      final parts = <String>[];
      for (final raw in content) {
        final block = _map(raw);
        final text = block?['text'];
        if (text is String &&
            (block?['type'] == null || block?['type'] == 'text')) {
          parts.add(text);
        }
      }
      if (parts.isNotEmpty) return parts.join('\n');
    }
    final partial = map['partialResult'];
    if (partial != null) return _resultText(partial);
    return map['text'] as String? ?? '';
  }

  void _startBlock(String messageId, int index, _BlockKind kind) {
    final block = _Block('$messageId:$index', kind);
    _blocks[index] = block;
    emit(
      ItemUpserted(
        nextSeq,
        block.id,
        kind == _BlockKind.thought
            ? ThinkingItem(text: '', tokens: 0, startedAt: DateTime.now())
            : const AssistantTextItem(''),
        streaming: true,
      ),
    );
  }

  void _delta(int index, String delta) {
    final block = _blocks[index];
    if (block == null) return;
    final offset = block.buffer.length;
    block.buffer.write(delta);
    emit(
      TextDelta(
        nextSeq,
        block.id,
        offset,
        delta,
        tokens: block.kind == _BlockKind.thought ? block.buffer.length : null,
      ),
    );
  }

  void _completeBlock(int index, {Object? authoritative}) {
    final block = _blocks.remove(index);
    if (block == null) return;
    block.clock.stop();
    final text = authoritative is String && authoritative.isNotEmpty
        ? authoritative
        : block.buffer.toString();
    emit(
      ItemCompleted(
        nextSeq,
        block.id,
        item: block.kind == _BlockKind.thought
            ? ThinkingItem(
                text: text,
                tokens: text.length,
                seconds: math.max(
                  1,
                  (block.clock.elapsedMilliseconds / 1000).round(),
                ),
              )
            : AssistantTextItem(text, at: DateTime.now()),
      ),
    );
  }

  void _endTurn({required bool interrupted}) {
    final turn = _turn;
    if (turn == null) return;
    for (final index in [..._blocks.keys]) {
      _completeBlock(index);
    }
    _blocks.clear();
    _messageId = null;
    final started = _turnStarted;
    _turn = null;
    _turnStarted = null;
    emit(
      TurnEnded(
        nextSeq,
        turn,
        interrupted: interrupted,
        worked: started == null ? null : DateTime.now().difference(started),
        finishedAt: DateTime.now(),
      ),
    );
    unawaited(_refreshStats());
  }

  static Map<String, Object?>? _map(Object? value) =>
      value is Map ? value.cast<String, Object?>() : null;
}

/// Pi's thinking levels: one list, each model keeping the one last picked
/// with it.
class _PiEffort implements ModelSetting {
  _PiEffort(this._kernel);

  final PiKernel _kernel;

  @override
  List<KernelOption> optionsFor(String model) => [
    for (final level in _kernel._effortLevels)
      KernelOption(level, _label(level), Icons.bolt_rounded, ''),
  ];

  @override
  bool get toggle => false;

  @override
  String? get selected => _kernel._thinkingLevel;

  @override
  String? selectedFor(String model) =>
      _kernel._effortByModel[model] ?? _kernel._thinkingLevel;

  @override
  void select(String model, String id) => _kernel._selectEffort(model, id);

  static String _label(String level) => switch (level) {
    'xhigh' => 'X-high',
    '' => '',
    _ => '${level[0].toUpperCase()}${level.substring(1)}',
  };
}

enum _BlockKind { thought, text }

class _Block {
  _Block(this.id, this.kind);

  final String id;
  final _BlockKind kind;
  final StringBuffer buffer = StringBuffer();
  final Stopwatch clock = Stopwatch()..start();
}

/// A command Pi answered with `success: false`.
class PiCommandError implements Exception {
  const PiCommandError(this.command, this.error);

  final String command;
  final String error;

  @override
  String toString() => 'Pi $command failed: $error';
}

/// A command Pi did not answer in time.
class PiTimeout implements Exception {
  const PiTimeout(this.command);

  final String command;

  @override
  String toString() => 'Pi $command timed out.';
}
