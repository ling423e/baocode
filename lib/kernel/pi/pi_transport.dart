import 'dart:async';
import 'dart:convert';

import 'pi_transport_stub.dart'
    if (dart.library.io) 'pi_transport_io.dart'
    as platform;

/// Pi's RPC mode as a long-lived child process: one JSON record a line on its
/// stdin and stdout, as `pi --mode rpc` speaks it.
abstract interface class PiTransport {
  /// Responses, notifications and extension UI requests, in order.
  Stream<Map<String, Object?>> get records;

  /// Writes one record, one line.
  void write(Map<String, Object?> record);

  /// Its exit code and the last of its stderr, once it is gone.
  Future<PiExit> get exited;

  /// Asks it to stop, and kills it when it does not in time.
  void close();
}

/// A Pi process that ended: its code, and the last of what it said on stderr.
class PiExit {
  const PiExit(this.code, this.stderr);

  final int code;
  final String stderr;
}

/// Pi could not start: not installed, or not runnable here.
class PiUnavailable implements Exception {
  const PiUnavailable(this.message, {this.detail});

  final String message;
  final String? detail;

  @override
  String toString() => detail == null ? message : '$message\n$detail';
}

/// What a Pi process starts with.
class PiLaunch {
  const PiLaunch({
    this.cwd,
    this.sessionPath,
    this.sessionDir,
    this.executable,
    this.environment = const {},
    this.noSession = false,
    this.host,
  });

  /// The project directory it works in.
  final String? cwd;

  /// An earlier session to continue: its file.
  final String? sessionPath;

  /// Where it keeps sessions, over the default (`--session-dir`).
  final String? sessionDir;

  /// The CLI to run; found on this machine when null.
  final String? executable;

  final Map<String, String> environment;

  /// Runs without keeping a session (`--no-session`).
  final bool noSession;

  /// The remote host to start it on; this machine when null.
  final String? host;
}

/// A child process, as both a local one and a remote one answer.
abstract interface class PiChild {
  Stream<List<int>> get stdout;
  Stream<List<int>> get stderr;
  Future<int> get exitCode;
  void write(List<int> bytes);
  Future<void> closeStdin();
  void kill({bool force});
}

/// Starts Pi's process: this machine's, or a remote host's.
abstract interface class PiProcessLauncher {
  Future<PiChild> start(PiLaunch launch);
}

/// A [PiTransport] over a child process's stdio: records in, records out.
class PiProcessTransport implements PiTransport {
  PiProcessTransport(this._child) {
    _child.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_line, onDone: _stdoutDone);
    _child.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen(_stderrLine);
    unawaited(
      _child.exitCode.then((code) {
        _code = code;
        _finish();
      }),
    );
  }

  final PiChild _child;
  final StreamController<Map<String, Object?>> _records =
      StreamController<Map<String, Object?>>.broadcast();
  final List<String> _stderr = [];
  final Completer<PiExit> _exit = Completer<PiExit>();
  int? _code;
  bool _stdoutClosed = false;

  @override
  Stream<Map<String, Object?>> get records => _records.stream;

  @override
  Future<PiExit> get exited => _exit.future;

  void _line(String line) {
    final text = line.trimRight();
    if (text.isEmpty) return;
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map<String, Object?>) {
        _records.add(decoded);
        return;
      }
    } on FormatException {
      // Not protocol: kept to say why it failed.
    }
    _stderrLine(text);
  }

  void _stderrLine(String line) {
    _stderr.add(line);
    if (_stderr.length > 30) _stderr.removeAt(0);
  }

  void _stdoutDone() {
    _stdoutClosed = true;
    _finish();
  }

  /// Ends once its last output is in: stdout done, and its code known.
  void _finish() {
    final code = _code;
    if (code == null || !_stdoutClosed || _exit.isCompleted) return;
    _exit.complete(PiExit(code, _stderr.join('\n')));
    unawaited(_records.close());
  }

  @override
  void write(Map<String, Object?> record) {
    if (_code != null) return;
    try {
      _child.write(utf8.encode('${jsonEncode(record)}\n'));
    } on StateError {
      // Closed under us: the exit follows.
    }
  }

  @override
  void close() {
    if (_code != null) return;
    unawaited(_child.closeStdin());
    // Closing stdin asks it to finish its work first; a second, forced
    // signal comes only when it does not.
    unawaited(
      Future<void>.delayed(const Duration(seconds: 1), () {
        if (_code == null) _child.kill(force: true);
      }),
    );
  }
}

/// Starts Pi on this machine (or a remote host, where that is configured).
Future<PiTransport> startPi(PiLaunch launch) => platform.startPi(launch);
