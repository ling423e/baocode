import 'dart:io';

import 'pi_transport.dart';

/// The Pi CLI found on this machine, and how to run it.
class PiCli {
  const PiCli(
    this.executable, {
    this.prefixArguments = const [],
    this.throughShell = false,
  });

  final String executable;

  /// Arguments before Pi's own (a `.js` entry run through `node`).
  final List<String> prefixArguments;

  /// Whether it is a shell script (`.cmd` / `.bat` on Windows).
  final bool throughShell;
}

/// Finds `pi` where npm, mise, Homebrew and the PATH put it, and asks it its
/// version once.
class PiLocator {
  static PiCli? _found;

  /// Forgets what was found, e.g. after an install.
  static void forget() => _found = null;

  static Future<PiCli> locate({String? executable}) async {
    final given = executable ?? Platform.environment['PI_BIN'];
    if (given != null && given.trim().isNotEmpty) {
      return _cliFor(given.trim());
    }
    if (_found case final found?) return found;

    for (final candidate in await _candidates()) {
      if (File(candidate).existsSync()) return _found = _cliFor(candidate);
    }
    throw const PiUnavailable(
      'Pi was not found.',
      detail:
          'Install it with npm (npm install -g @earendil-works/pi-coding-agent) '
          'or set PI_BIN to its path.',
    );
  }

  /// Its version, as `pi --version` says it; null when it cannot run.
  static Future<String?> version(PiCli cli) async {
    try {
      final result = await Process.run(cli.executable, [
        ...cli.prefixArguments,
        '--version',
      ], runInShell: cli.throughShell).timeout(const Duration(seconds: 10));
      if (result.exitCode != 0) return null;
      final out = (result.stdout as String).trim();
      return out.isEmpty ? null : out.split('\n').first.trim();
    } on Object {
      return null;
    }
  }

  static Future<List<String>> _candidates() async {
    final found = <String>[];
    try {
      final where = await Process.run(Platform.isWindows ? 'where' : 'which', [
        'pi',
      ]).timeout(const Duration(seconds: 5));
      if (where.exitCode == 0) {
        for (final line in (where.stdout as String).split('\n')) {
          final path = line.trim();
          if (path.isNotEmpty && File(path).existsSync() && _runnable(path)) {
            found.add(path);
          }
        }
      }
    } on Object {
      // No PATH lookup: the known places below still apply.
    }

    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    final appData = Platform.environment['APPDATA'];
    final localAppData = Platform.environment['LOCALAPPDATA'];
    if (Platform.isWindows) {
      if (appData != null) {
        found.addAll(['$appData\\npm\\pi.cmd', '$appData\\npm\\pi.exe']);
      }
      if (localAppData != null) {
        found.add('$localAppData\\Programs\\pi\\pi.exe');
      }
    } else if (home != null) {
      found.addAll([
        '$home/.local/bin/pi',
        '/opt/homebrew/bin/pi',
        '/usr/local/bin/pi',
        '$home/.npm-global/bin/pi',
        '$home/.bun/bin/pi',
      ]);
    }
    return found.toSet().toList();
  }

  /// Windows runs a `.exe`, or a `.cmd`/`.bat` through the shell; npm's
  /// extensionless `pi` is a shell script there, which it cannot start.
  static bool _runnable(String path) {
    if (!Platform.isWindows) return true;
    final lower = path.toLowerCase();
    return lower.endsWith('.exe') ||
        lower.endsWith('.cmd') ||
        lower.endsWith('.bat');
  }

  static PiCli _cliFor(String path) {
    final lower = path.toLowerCase();
    final shell =
        Platform.isWindows &&
        (lower.endsWith('.cmd') || lower.endsWith('.bat'));
    return PiCli(path, throughShell: shell);
  }
}
