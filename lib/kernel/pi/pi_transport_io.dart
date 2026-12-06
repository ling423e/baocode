import 'dart:async';
import 'dart:io';

import 'pi_locator.dart';
import 'pi_transport.dart';

/// Starts `pi --mode rpc` on this machine.
Future<PiTransport> startPi(PiLaunch launch) async {
  final child = await LocalPiProcessLauncher().start(launch);
  return PiProcessTransport(child);
}

/// Starts Pi's process on this machine (a remote host has its own launcher).
class LocalPiProcessLauncher implements PiProcessLauncher {
  @override
  Future<PiChild> start(PiLaunch launch) async {
    final cli = await PiLocator.locate(executable: launch.executable);
    final arguments = [
      '--mode',
      'rpc',
      if (launch.noSession)
        '--no-session'
      else if (launch.sessionPath case final path?) ...[
        '--session',
        path,
      ],
      if (launch.sessionDir case final dir?) ...['--session-dir', dir],
    ];
    try {
      final process = await Process.start(
        cli.executable,
        [...cli.prefixArguments, ...arguments],
        workingDirectory: launch.cwd,
        environment: launch.environment,
        includeParentEnvironment: true,
        runInShell: cli.throughShell,
      );
      return _ProcessChild(process);
    } on ProcessException catch (error) {
      throw PiUnavailable(
        'Pi could not start.',
        detail: '${cli.executable}\n${error.message}',
      );
    }
  }
}

class _ProcessChild implements PiChild {
  _ProcessChild(this._process);

  final Process _process;

  @override
  Stream<List<int>> get stdout => _process.stdout;

  @override
  Stream<List<int>> get stderr => _process.stderr;

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  void write(List<int> bytes) {
    try {
      _process.stdin.add(bytes);
    } on StateError {
      // Closed under us: the exit follows.
    }
  }

  @override
  Future<void> closeStdin() async {
    try {
      await _process.stdin.close();
    } on StateError {
      // Already closed.
    }
  }

  @override
  void kill({bool force = false}) {
    if (force && Platform.isWindows) {
      // Its extensions are children of it: the whole tree goes.
      unawaited(
        Process.run('taskkill', [
          '/pid',
          '${_process.pid}',
          '/T',
          '/F',
        ]).then<void>((_) {}, onError: (Object _) => _process.kill()),
      );
    } else {
      _process.kill();
    }
  }
}
